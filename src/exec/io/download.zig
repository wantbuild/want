const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const wantfs = @import("wantfs");
const zigcelium = @import("zigcelium");
const oci = @import("oci");
const git = @import("git");
const dirhash = @import("dirhash");
const connect_timeout = @import("connect_timeout.zig");

const sha2 = std.crypto.hash.sha2;
const Sha1 = std.crypto.hash.Sha1;
const Blake3 = std.crypto.hash.Blake3;

const blake3_salt: [32]u8 = @splat(0);

/// chunk_size is the byte range of one parallel-download chunk. 1 MiB keeps
/// a handful of in-flight chunks within a few MiB while staying large enough
/// that per-request overhead is negligible.
const chunk_size: u64 = 1 << 20;

/// chunk_stack_size is the stack size for the chunk-fetch worker threads,
/// created via a dedicated `std.Io.Threaded`. The default is 16 MiB, and a
/// 512 KiB stack was not enough for a TLS handshake in debug builds (the
/// worker faults inside `std.crypto.tls.Client.init`), so 1 MiB leaves margin
/// while staying small; the workers read bodies into owned heap buffers, not
/// the stack.
const chunk_stack_size = 1 << 20;

/// max_chunk_workers caps how many range requests a parallel download keeps
/// in flight, bounding peak memory at roughly (max_chunk_workers + 1) chunks.
const max_chunk_workers = 8;

/// warn logs a recoverable download diagnostic (a URL that will be retried or
/// dropped, a fallback attempt). Suppressed in test builds: the tests drive
/// these fallbacks on purpose, and stderr written by a passing test is
/// captured by the build runner and reported as a phantom failure (DEV.md).
fn warn(comptime fmt: []const u8, args: anytype) void {
    if (comptime builtin.is_test) return;
    std.log.warn(fmt, args);
}

pub const FileTask = struct {
    /// each URL must have one of the following schemas
    /// http
    /// https
    urls: [][]const u8,
    /// hash is the content-address of the file, verified against the
    /// downloaded bytes. A spore program expresses it as a `@<64 hex>` CID
    /// literal, which marshals as an Array[Bit, 256] (stores.CID).
    hash: stores.CID,
    /// algo is the hash algorithm the downloaded bytes are verified with.
    /// SHA1, SHA256, and BLAKE3 are supported.
    algo: HashAlgo,
    /// compression is the compression the downloaded payload is in. The
    /// payload is verified against `hash` as downloaded, then decompressed;
    /// the returned file holds the decompressed bytes.
    compression: CompressionFormat = .NONE,
};

/// HashAlgo names the hash algorithm a task's content-address is computed
/// with. A SHA1 digest occupies the leading 20 bytes of the 32-byte hash with
/// a zero trailing 12 (see looksLikeSHA1).
///
/// The variant names are part of the enum's content-addressed mark, so they
/// must match the Spore stdlib's build.HashAlgo spellings exactly.
pub const HashAlgo = enum {
    SHA1,
    SHA256,
    BLAKE3,
};

/// ArchiveFormat is the archive container used by a tree payload. `DEB` is a
/// Debian binary package: an ar archive wrapping a `data.tar.*` member.
/// `APK` is an Alpine package: concatenated gzip streams, each wrapping a tar
/// segment (signature, control metadata, and payload). The control metadata
/// entries at the archive root (`.PKGINFO`, `.SIGN.*`, scripts) are not part
/// of the installed tree and are skipped.
///
/// The variant names are part of the enum's content-addressed mark, so they
/// must match the Spore stdlib's build.ArchiveFormat spellings exactly.
pub const ArchiveFormat = enum {
    ZIP,
    TAR,
    DEB,
    APK,
};

/// CompressionFormat is the compression applied to a downloaded payload.
/// `NONE` is an uncompressed payload; GZIP, XZ, and ZSTD are supported. It is
/// always declared by the task, so the bytes are never sniffed for a
/// compression magic.
///
/// The variant names are part of the enum's content-addressed mark, so they
/// must match the Spore stdlib's build.CompressionFormat spellings exactly.
pub const CompressionFormat = enum {
    NONE,
    GZIP,
    XZ,
    ZSTD,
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
    /// algo is the hash algorithm the downloaded bytes are verified with.
    /// SHA1, SHA256, and BLAKE3 are supported.
    algo: HashAlgo,
    /// format is the archive format the downloaded content is in.
    format: ArchiveFormat,
    /// compression is the compression applied to the archive payload: the
    /// outer archive for TAR and ZIP, or the data.tar member for DEB (the ar
    /// container itself is never compressed). `NONE` is uncompressed.
    compression: CompressionFormat = .NONE,
};

/// OCIImageTask pulls a container image from a Docker/OCI registry and
/// writes it into a wantfs filesystem, returning the resulting root tree.
///
/// `url` is the registry base URL including the /v2/ API path component, e.g.
/// "https://ghcr.io/v2/". `repo` is the repository path, e.g.
/// "rblaine95/debian". The fetch URLs are formed as "{url}{repo}" plus the
/// manifests/blobs subpaths. `hash` is the digest of the image manifest (the
/// image id) and `algo` is the hash algorithm used to verify the manifest and
/// every blob against its content-address digest.
pub const OCIImageTask = struct {
    /// url is the registry base URL including the /v2/ API path component.
    /// schema must be http or https.
    url: []const u8,
    /// repo is the repository path component of the image, e.g. "rblaine95/debian".
    repo: []const u8,
    /// algo is the hash algorithm, sha256 and blake3 are supported.
    algo: []const u8,
    /// hash is the digest of the image manifest (the image id).
    hash: stores.CID,
};

/// GitCommitTreeTask fetches one commit from a repository and imports its
/// tree into a wantfs filesystem, returning the resulting root tree.
///
/// `url` is any URL the git binary accepts for fetch (https, ssh, file, or a
/// local path). Only the requested commit is fetched, at depth 1, into a bare
/// repository in the job's scratch directory.
pub const GitCommitTreeTask = struct {
    /// url is the repository to fetch from. schema must be one git supports.
    url: []const u8,
    /// commit is the commit whose tree is imported. A git sha1 object ID
    /// occupies the leading 20 bytes of the CID with the trailing 12 bytes
    /// zero (see looksLikeSHA1); any other value is a sha256 object ID.
    commit: stores.CID,
};

/// looksLikeSHA1 reports whether `cid` carries a git SHA-1 object ID: the
/// first 20 bytes are the digest and the trailing 12 bytes are all zero.
/// A sha256 ID fills all 32 bytes, so a zero tail identifies sha1.
pub fn looksLikeSHA1(cid: stores.CID) bool {
    const bytes: [32]u8 = @bitCast(cid);
    return std.mem.allEqual(u8, bytes[20..], 0);
}

/// gitIdFromCid decodes a task's commit hash into a git object ID: a
/// sha1-shaped CID (see looksLikeSHA1) carries 20 digest bytes, anything else
/// the full 32.
fn gitIdFromCid(cid: stores.CID) !git.ID {
    const bytes: [32]u8 = @bitCast(cid);
    if (looksLikeSHA1(cid)) return git.ID.fromBytes(bytes[0..20]);
    return git.ID.fromBytes(bytes[0..32]);
}

/// DownloadCtx is the context handed to a download.checked callback: the job
/// port it uses to spawn network-capable child jobs, and the internet
/// capability port it may grant them. Its shape mirrors the spore stdlib's
/// download.DownloadCtx (`(#Struct {.jobs = JobCtx .internet = (#Port Unit
/// Unit)})`). By convention the jobs port comes first, matching build.Ctx.
pub const DownloadCtx = struct {
    jobs: exec_root.JobPort,
    internet: myc.Port(void, void),
};

/// DownloadCtxM is DownloadCtx mapped into its marshaled (mycelium) form. The
/// Proc in/out types must be mycelium value types, so CheckedTask.fs uses this
/// mapping even though execChecked constructs the plain DownloadCtx struct.
pub const DownloadCtxM = exec_root.task_marshaller.typeOfMarshal(DownloadCtx);

/// CheckedInput is the value handed to a download.checked callback: the
/// DownloadCtx (the job system and the freshly interned internet capability)
/// paired with the task's opaque `input` AnyValue. Pairing the two in a
/// Product keeps DownloadCtx itself capability-only, while still letting the
/// callback receive whatever data the task carries; the callback recovers it
/// with #unwrap. The field order mirrors the spore stdlib's
/// `(#Product DownloadCtx AnyValue)`.
pub const CheckedInput = myc.Product(&.{ DownloadCtxM, myc.AnyValue });

/// CheckedTask runs a build-context callback that produces a filesystem and
/// verifies the result against `hash`. The callback is applied to
/// `Product[DownloadCtx, input]` with an internet capability port injected
/// into its context; the resulting filesystem is dirhashed with BLAKE3 (see
/// segmentDirhash) and must match `hash`. Because the dirhash covers file
/// names and contents rather than the wantfs serialization, a wantfs format
/// change does not invalidate a pinned checksum. This lets a spore program
/// implement a download whose output is audited against a pinned
/// content-address, with any inputs to the callback carried as an opaque
/// AnyValue.
pub const CheckedTask = struct {
    /// fs is a Proc from a `Product[DownloadCtx, input]` to a wantfs
    /// filesystem.
    fs: myc.Proc(CheckedInput, wantfs.MSegment),
    /// input is the AnyValue the callback receives alongside DownloadCtx. The
    /// executor treats it as opaque; the callback unwraps it to the shape it
    /// expects.
    input: myc.AnyValue,
    /// hash is the dirhash/BLAKE3 checksum of the returned filesystem's file
    /// names and contents.
    hash: stores.CID,
};

/// The download op names. They are the stable identifiers spore programs ask
/// for; the move into the io package does not rename them.
pub const OP_FILE = "download.file";
pub const OP_TREE = "download.tree";
pub const OP_OCI_IMAGE = "download.oci_image";
pub const OP_CHECKED = "download.checked";
pub const OP_GIT_COMMIT_TREE = "download.git_commit_tree";

// op_names is the download op family, advertised by the io executor.
pub const op_names = [_][]const u8{ OP_FILE, OP_TREE, OP_OCI_IMAGE, OP_CHECKED, OP_GIT_COMMIT_TREE };

/// TransferState is the progress state a download job hooks: the bytes
/// received and kept so far, the expected total (0 when the server did not
/// report one), and when the transfer started. The counters are atomic, so
/// the job's own thread can update them while the renderer reads them under
/// the job's task-state read lock. Bytes from aborted or hash-mismatched
/// attempts are discarded, so they never count: the code counting an attempt
/// subtracts them again when the attempt is abandoned.
pub const TransferState = struct {
    total: std.atomic.Value(u64) = .init(0),
    done: std.atomic.Value(u64) = .init(0),
    /// started_ms is written before the state is hooked and never changes.
    started_ms: i128 = 0,

    fn add(self: *TransferState, n: u64) void {
        _ = self.done.fetchAdd(n, .monotonic);
    }

    /// sub removes `n` bytes of an attempt whose bytes were discarded. The
    /// caller never subtracts more than it added for the attempt.
    fn sub(self: *TransferState, n: u64) void {
        _ = self.done.fetchSub(n, .monotonic);
    }

    fn setTotal(self: *TransferState, total: u64) void {
        self.total.store(total, .monotonic);
    }
};

/// Counted is a Reader middleware that reports the bytes it passes to the
/// transfer state while accumulating them in `counted`, so the caller can
/// subtract them when the attempt is discarded. Only the bytes this attempt
/// reads pass through it, matching the hasher it wraps.
const Counted = struct {
    in: *std.Io.Reader,
    prog: *TransferState,
    counted: *u64,
    reader: std.Io.Reader,

    fn init(in: *std.Io.Reader, prog: *TransferState, counted: *u64, buffer: []u8) Counted {
        return .{
            .in = in,
            .prog = prog,
            .counted = counted,
            .reader = .{
                .vtable = &.{
                    .stream = stream,
                    .readVec = readVec,
                    .discard = discard,
                },
                .buffer = buffer,
                .end = 0,
                .seek = 0,
            },
        };
    }

    fn add(self: *Counted, n: usize) void {
        self.counted.* += n;
        self.prog.add(n);
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Counted = @alignCast(@fieldParentPtr("reader", r));
        const data = limit.slice(try w.writableSliceGreedy(1));
        var vec: [1][]u8 = .{data};
        const n = try self.in.readVec(&vec);
        self.add(n);
        w.advance(n);
        return n;
    }

    fn readVec(r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *Counted = @alignCast(@fieldParentPtr("reader", r));
        // Like std's Hashed middleware: route writes through the reader's
        // own buffer when a destination slice is empty, so a caller that
        // reads into the buffered form makes progress.
        var vecs: [8][]u8 = undefined; // Arbitrarily chosen amount.
        const dest_n, const data_size = try r.writableVector(&vecs, data);
        const dest = vecs[0..dest_n];
        const n = try self.in.readVec(dest);
        self.add(n);
        if (n > data_size) {
            r.end += n - data_size;
            return data_size;
        }
        return n;
    }

    fn discard(r: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.Error!usize {
        const self: *Counted = @alignCast(@fieldParentPtr("reader", r));
        const n = try self.in.discard(limit);
        self.add(n);
        return n;
    }
};

/// hookTransfer publishes a fresh TransferState on the download job: the
/// caller defers jc.unhook() for the duration of the transfer.
fn hookTransfer(jc: *sys.Ctx, state: *TransferState) void {
    state.* = .{ .started_ms = std.Io.Timestamp.now(jc.io, .real).toMilliseconds() };
    jc.hook(@ptrCast(state));
}

/// execFile downloads from the URLs in order until one of them matches
/// task.hash. The matching content is streamed into wantfs and its root is
/// returned marshalled as an AnyValue. If no URL matches, an error is
/// returned.
///
/// task.compression is the compression of the downloaded payload; the
/// hash covers the bytes as downloaded and the returned file holds the
/// decompressed bytes. The body streams through the decompressor, so a
/// compressed payload is never buffered whole (it takes the full-body GET
/// path even with several URLs).
pub fn execFile(jc: *sys.Ctx, task: FileTask) !sys.Result {
    var progress: TransferState = undefined;
    hookTransfer(jc, &progress);
    defer jc.unhook();

    const root = try downloadMatching(jc, &progress, task.urls, task.hash, task.algo, task.compression);
    // makeAnyValue marshals the segment's index into the store, so its cloned
    // path buffers are not needed once the value exists.
    defer root.deinit(jc.allocator);
    return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, jc.io, jc.store.wo(), root) } };
}

/// execTree downloads an archive matching task.hash and expands it into a
/// wantfs filesystem, returning its root marshalled as an AnyValue.
///
/// With more than one URL the archive is first attempted as a parallel
/// chunked download (see parallelBytes); if that is not possible the
/// archive is fetched whole, trying URLs in a random order until one
/// matches task.hash. The verified archive is decompressed per
/// task.compression before task.format is expanded.
pub fn execTree(jc: *sys.Ctx, task: TreeTask) !sys.Result {
    var progress: TransferState = undefined;
    hookTransfer(jc, &progress);
    defer jc.unhook();

    const order = try randomOrder(jc, task.urls.len);
    defer jc.allocator.free(order);

    if (task.urls.len > 1) {
        const archive: ?[]u8 = switch (task.algo) {
            .SHA1 => try parallelBytes(Sha1, jc, &progress, task.urls, order, task.hash, .{}),
            .SHA256 => try parallelBytes(sha2.Sha256, jc, &progress, task.urls, order, task.hash, .{}),
            .BLAKE3 => try parallelBytes(Blake3, jc, &progress, task.urls, order, task.hash, .{ .key = blake3_salt }),
        };
        if (archive) |bytes| {
            defer jc.allocator.free(bytes);
            return try treeResult(jc, bytes, task.format, task.compression);
        }
        // The parallel attempt was discarded; its bytes are already removed
        // from the count and the fallback's total is unknown.
        progress.setTotal(0);
    }

    var connect_io = connect_timeout.wrap(jc.io);
    var client = std.http.Client{
        .allocator = jc.allocator,
        .io = connect_io.io(),
    };
    defer client.deinit();

    for (order) |i| {
        const url = task.urls[i];
        const uri = std.Uri.parse(url) catch continue;

        const archive = downloadBytes(jc, &client, uri) catch |err| {
            warn("download.tree: {s}: {s}", .{ url, @errorName(err) });
            continue;
        };
        defer jc.allocator.free(archive);

        // A whole-body fetch reports its bytes once the body has arrived; a
        // mismatch discards them again.
        progress.add(archive.len);
        if (!digestMatches(task.algo, archive, task.hash)) {
            progress.sub(archive.len);
            warn("download.tree: {s}: hash mismatch", .{url});
            continue;
        }

        return try treeResult(jc, archive, task.format, task.compression);
    }
    return error.NoUrlMatchesHash;
}

fn isUriUnreserved(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

/// encodeRepoPath percent-encodes each OCI repository path segment while
/// preserving the slash separators. Empty, "." and ".." segments are rejected.
fn encodeRepoPath(alloc: std.mem.Allocator, repo: []const u8) ![]u8 {
    if (repo.len == 0) return error.InvalidRepository;
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    var it = std.mem.splitScalar(u8, repo, '/');
    var first = true;
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.InvalidRepository;
        if (!first) try out.writer.writeByte('/');
        first = false;
        try std.Uri.Component.percentEncode(&out.writer, segment, isUriUnreserved);
    }
    return out.toOwnedSlice();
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
/// digest under `task.algo` before being committed. The resulting Segment is
/// returned marshalled as an AnyValue.
pub fn execOciImage(jc: *sys.Ctx, task: OCIImageTask) !sys.Result {
    // The registry repository base URL is the task URL (the registry host
    // including /v2/) with the repository path resolved into it. Each path
    // segment is percent-encoded so a repository name cannot inject URL
    // separators or query syntax.
    const encoded_repo = try encodeRepoPath(jc.allocator, task.repo);
    defer jc.allocator.free(encoded_repo);
    const base = try std.fmt.allocPrint(jc.allocator, "{s}{s}", .{ task.url, encoded_repo });
    defer jc.allocator.free(base);
    var connect_io = connect_timeout.wrap(jc.io);
    var reg = try oci.Client.init(jc.allocator, connect_io.io(), base, task.algo, null);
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

    var w = try wantfs.Writer.init(jc.allocator, jc.store.wo());
    defer w.deinit();

    // Emit the layout directory entries first so materialize creates the
    // parent directories before the blobs below (paths are in strictly
    // increasing byte order: blobs/ < blobs/sha256/ < blobs/sha256/<hex>).
    try w.startFile(jc.io, "blobs/", 0o040000 | 0o755);
    try w.startFile(jc.io, "blobs/sha256/", 0o040000 | 0o755);

    var path_buf: [128]u8 = undefined;
    for (blobs.items) |blob| {
        const path = try std.fmt.bufPrint(&path_buf, "blobs/sha256/{s}", .{blob.hex[0..]});
        try w.putFile(jc.io, path, 0o100644, blob.data);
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
    try w.putFile(jc.io, "index.json", 0o100644, index_json);

    try w.putFile(jc.io, "oci-layout", 0o100644, "{\"imageLayoutVersion\":\"1.0.0\"}");

    const root = try (try w.flush(jc.io)).clone(w.allocator);
    // makeAnyValue marshals the segment's index into the store, so its cloned
    // path buffers are not needed once the value exists.
    defer root.deinit(w.allocator);
    return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, jc.io, jc.store.wo(), root) } };
}

/// segmentIsDir reports whether a wantfs entry is a directory: an explicit
/// directory entry (mode 0o040000) or a tar-style entry whose name ends in
/// '/' with no file-type bits set. Everything else (regular files and
/// symlinks, whose stored content is the link target) is hashed as a file.
fn segmentIsDir(path: []const u8, mode: u32) bool {
    const type_bits = mode & 0o170000;
    if (type_bits == 0o040000) return true;
    return type_bits == 0 and std.mem.endsWith(u8, path, "/");
}

/// segmentDirhash fingerprints a wantfs tree with dirhash/BLAKE3: it hashes
/// every non-directory file's name and contents. The names and contents are
/// read straight from the segment, so the digest does not depend on the
/// segment's serialization and a wantfs format change does not invalidate a
/// pinned checksum.
pub fn segmentDirhash(io: std.Io, allocator: std.mem.Allocator, ro: stores.RO, seg: wantfs.Segment) !stores.CID {
    // One pass over the tree: an `.info` entry opens a file, the following
    // `.extent` entries stream its bytes into that file's hasher, and the
    // next `.info` closes it. Walking once and hashing extents in place is
    // what keeps this linear; looking each name up again with readFileAlloc
    // would re-walk the index from the root per file.
    var entries = std.array_list.Managed(dirhash.Entry(dirhash.Blake3)).init(allocator);
    defer {
        for (entries.items) |e| allocator.free(e.name);
        entries.deinit();
    }

    const buf = try allocator.alloc(u8, stores.MAX_BLOB_SIZE);
    defer allocator.free(buf);

    var it = try wantfs.Iter.init(io, allocator, ro, seg, .{});
    defer it.deinit();

    var cur_name: ?[]u8 = null;
    var cur = dirhash.Blake3.init();
    while (try it.next(io)) |entry| {
        switch (entry.value) {
            .info => |info| {
                if (cur_name) |name| {
                    var digest: [dirhash.Blake3.digest_length]u8 = undefined;
                    cur.final(&digest);
                    try entries.append(.{ .name = name, .digest = digest });
                    cur_name = null;
                }
                const path = entry.key.path;
                if (path.len == 0) continue; // the root is implicit.
                if (segmentIsDir(path, info.mode)) continue;
                cur_name = try allocator.dupe(u8, path);
                cur = dirhash.Blake3.init();
            },
            .extent => |ext| {
                if (cur_name == null) continue;
                const n = try ro.get(io, ext.ref, buf[0..ext.len]);
                if (n != ext.len) return error.InvalidLoadSize;
                cur.update(buf[0..n]);
            },
        }
    }
    if (cur_name) |name| {
        var digest: [dirhash.Blake3.digest_length]u8 = undefined;
        cur.final(&digest);
        try entries.append(.{ .name = name, .digest = digest });
    }

    const digest = try dirhash.hashDigests(dirhash.Blake3, allocator, entries.items);
    return @bitCast(digest);
}

/// execChecked applies the callback `task.fs` to
/// `Product[DownloadCtx, task.input]` with an internet capability port
/// injected into its context, then verifies that the returned filesystem's
/// dirhash/BLAKE3 fingerprint is `task.hash`.
///
/// The callback is run as an mvm.apply child job. Its DownloadCtx carries
/// only the two capabilities it is granted: the job system (so it can
/// spawn/await download and container ops) and a freshly interned internet
/// port. The internet port is dropped as soon as the child job has
/// returned, so the capability cannot leak past this task. The child's
/// result is the FS AnyValue itself; the FS is dirhashed over its file names
/// and contents (independent of the wantfs serialization), and a mismatch
/// returns a Failure whose message carries the actual checksum (so the caller
/// can update the pinned value) rather than a bare error.
pub fn execChecked(system: *sys.System, jc: *sys.Ctx, task: CheckedTask) !sys.Result {
    const io = jc.io;
    const wo = jc.store.wo();

    // Intern the internet capability. Drop it when the job returns (on
    // every path) so the token is deactivated rather than left in the
    // system's port table.
    const internet = try system.add_port(.{ .internet = {} });
    defer system.drop_port(internet);

    // The context carries the job system and internet, jobs first.
    const sys_token = sys.System.MycPort{ .token = 0 };
    const ctx = DownloadCtx{
        .jobs = .{ .token = sys_token.token },
        .internet = internet,
    };
    // The callback input is Product[DownloadCtx, task.input]: pair the
    // marshaled context with the opaque task input.
    const ctx_val = try exec_root.task_marshaller.marshal(DownloadCtx, io, wo, ctx);
    const pin = CheckedInput{ .data = .{ .@"0" = ctx_val, .@"1" = task.input } };
    const input = try zigcelium.makeAnyValue(CheckedInput, io, wo, pin);

    // Apply the callback as an mvm.apply child job, mirroring spore.run.
    const main = try zigcelium.makeAnyValue(myc.Proc(CheckedInput, wantfs.MSegment), io, wo, task.fs);
    const apply = exec_root.mvm.ApplyTask{ .main = main, .input = input };
    const apply_task = sys.Task{
        .op_name = try myccanon.SmallString.init(exec_root.mvm.OP_APPLY),
        .input = try exec_root.task_marshaller.makeAnyValue(exec_root.mvm.ApplyTask, io, wo, apply),
    };
    const id = try jc.spawn(apply_task, jc.budget);
    try jc.start(id);
    const fut = try jc.future(id);
    const res = try fut.await(io);
    const got = switch (res) {
        .ok => |ok| ok.value,
        .err => return res,
    };

    // The apply result is already the callback's FS AnyValue. Load the
    // segment and dirhash its file names and contents with BLAKE3; refuse to
    // return anything that does not match. On a mismatch, report the actual
    // checksum in the Failure message so the user can update the pinned
    // value.
    const seg = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, io, jc.allocator, jc.store.ro(), got);
    defer seg.deinit(jc.allocator);
    const actual = try segmentDirhash(io, jc.allocator, jc.store.ro(), seg);
    if (actual != task.hash) {
        // An empty tree means the callback produced nothing. That is never a
        // pin to update: a fetch that could not complete (a failed command, a
        // network error, an OOM) returns the empty output mount, and only the
        // misleading empty-tree checksum would surface. Report the empty
        // result instead so a failed download is not mistaken for a bad pin.
        if (seg.index.cumm_count == 0) {
            const message = "checked download produced an empty filesystem; the fetch did not complete";
            const f = exec_root.Failure{
                .code = try zigcelium.marshal([]const u8, io, wo, "EmptyDownload"),
                .message = try zigcelium.marshal([]const u8, io, wo, message),
                .trace = try zigcelium.marshal([]const u8, io, wo, ""),
            };
            return .{ .err = try exec_root.task_marshaller.makeAnyValue(exec_root.Failure, io, wo, f) };
        }
        var expected_buf: [64]u8 = undefined;
        var actual_buf: [64]u8 = undefined;
        const expected_hex = oci.cidToHex(task.hash, &expected_buf);
        const actual_hex = oci.cidToHex(actual, &actual_buf);
        const message = try std.fmt.allocPrint(
            jc.allocator,
            "checksum mismatch: got @{s}, want @{s}; update the pinned checksum to the got value",
            .{ actual_hex, expected_hex },
        );
        defer jc.allocator.free(message);
        const f = exec_root.Failure{
            .code = try zigcelium.marshal([]const u8, io, wo, "HashMismatch"),
            .message = try zigcelium.marshal([]const u8, io, wo, message),
            .trace = try zigcelium.marshal([]const u8, io, wo, ""),
        };
        return .{ .err = try exec_root.task_marshaller.makeAnyValue(exec_root.Failure, io, wo, f) };
    }
    // The audit above proved `got` is exactly the tree under the pinned
    // `task.hash`, so the result is hermetic and safe to cache even though the
    // callback was network-enabled.
    // Dropping the callback's do_not_cache mark is what lets the task cache
    // serve a repeated checked fetch instead of re-running its container: the
    // protobuf smoke's spore program evaluates the same plugin installs many
    // times in one run, and before this each evaluation re-ran `go install`.
    return .{ .ok = .{ .value = got, .do_not_cache = false } };
}

/// execGitCommitTree fetches the commit `task.commit` from the repository
/// at `task.url` into a bare, shallow repository in the job scratch,
/// imports the commit's tree through the executor's persistent git cache,
/// and returns the resulting fs as an AnyValue.
pub fn execGitCommitTree(cache: *wantfs.GitImporter.Cache, jc: *sys.Ctx, task: GitCommitTreeTask) !sys.Result {
    const io = jc.io;
    const alloc = jc.allocator;

    const id = try gitIdFromCid(task.commit);
    const repo = try fetchCommit(jc, alloc, task.url, id);
    defer repo.dir.close(io);

    const imp = wantfs.GitImporter.init(repo, cache, jc.store.wo(), null);
    const seg = try imp.importCommit(io, alloc, id);
    defer seg.deinit(alloc);
    return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, io, jc.store.wo(), seg) } };
}

// fetchCommit initializes a bare repository in the job's scratch directory,
// fetches `id` from `url` into it at depth 1, and returns the open Repo. A
// bare repo is enough because the GitImporter reads objects directly; no
// checkout is materialized. A server that refuses fetching an object ID that
// is not an advertised ref gets a shallow fetch of the remote's heads as a
// retry, so a reachable commit still imports without pulling full history.
fn fetchCommit(jc: *sys.Ctx, alloc: std.mem.Allocator, url: []const u8, id: git.ID) !git.Repo {
    const io = jc.io;
    const job_dir = try jc.dir();
    try job_dir.createDirPath(io, "repo");
    var repo_dir = try job_dir.openDir(io, "repo", .{});
    errdefer repo_dir.close(io);

    // The repository's object format must match the commit hash: a sha1
    // repository cannot store a sha256 object ID and vice versa.
    const init_argv: []const []const u8 = switch (id) {
        .sha1 => &.{ "init", "--bare", "-q" },
        .sha256 => &.{ "init", "--bare", "-q", "--object-format=sha256" },
    };
    try runGit(io, alloc, repo_dir, init_argv);

    var hex_buf: [git.MAX_HEX_LEN]u8 = undefined;
    const hex = id.hex(&hex_buf);
    runGit(io, alloc, repo_dir, &.{ "fetch", "--depth=1", "--no-tags", "--", url, hex }) catch |err| switch (err) {
        error.GitCommandFailed => {
            warn("download.git_commit_tree: fetching {s} directly failed; fetching refs", .{hex});
            try runGit(io, alloc, repo_dir, &.{ "fetch", "--depth=1", "--no-tags", "--", url, "+refs/heads/*:refs/heads/*" });
        },
        else => return err,
    };

    return git.Repo.openBare(repo_dir, io);
}

// runGit runs one git subcommand with `cwd` as its working directory. A
// nonzero exit is error.GitCommandFailed; the command's stderr is logged.
fn runGit(io: std.Io, alloc: std.mem.Allocator, cwd: std.Io.Dir, args: []const []const u8) !void {
    var argv: [16][]const u8 = undefined;
    argv[0] = "git";
    std.debug.assert(args.len + 1 <= argv.len);
    @memcpy(argv[1 .. 1 + args.len], args);

    const res = try std.process.run(alloc, io, .{
        .argv = argv[0 .. 1 + args.len],
        .cwd = .{ .dir = cwd },
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
    });
    defer {
        alloc.free(res.stdout);
        alloc.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) {
        warn("git {s}: {s}", .{ args[0], std.mem.trim(u8, res.stderr, " \n\r\t") });
        return error.GitCommandFailed;
    }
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
fn downloadBytes(jc: *sys.Ctx, client: *std.http.Client, uri: std.Uri) ![]u8 {
    var sink = std.Io.Writer.Allocating.init(jc.allocator);
    defer sink.deinit();

    const res = try client.fetch(.{
        .location = .{ .uri = uri },
        .response_writer = &sink.writer,
    });
    if (res.status != .ok) return error.DownloadFailed;
    return sink.toOwnedSlice();
}

// treeResult expands a hash-verified archive into wantfs and wraps the
// resulting root as the op's AnyValue result.
fn treeResult(jc: *sys.Ctx, archive: []const u8, format: ArchiveFormat, compression: CompressionFormat) !sys.Result {
    const root = switch (format) {
        .TAR => try extractTar(jc, archive, compression),
        .ZIP => try extractZip(jc, archive, compression),
        .DEB => try extractDeb(jc, archive, compression),
        .APK => try extractApk(jc, archive),
    };
    // makeAnyValue marshals the segment's index into the store, so its cloned
    // path buffers are not needed once the value exists.
    defer root.deinit(jc.allocator);
    return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, jc.io, jc.store.wo(), root) } };
}

/// zstd_max_window caps the window the Inflater will buffer for a zstd
/// payload. It is the zstd CLI's default decoder limit (128 MiB): a frame
/// declaring a larger window fails with WindowOversize instead of asking for
/// unbounded memory.
const zstd_max_window: u32 = 128 * 1024 * 1024;

/// zstdWindowLen returns the sliding window the zstd frame at the head of
/// `input` requires, without consuming any of it. The decompressor must be
/// given a buffer at least that large, and its library default (8 MiB)
/// rejects frames compressed with a bigger window (e.g. the Arch bootstrap
/// tarball, whose window is 128 MiB). The default is returned when the header
/// is not a zstd frame or describes one the decompressor rejects anyway (a
/// dictionary, a truncated header), and when the frame declares a window
/// above `zstd_max_window`, so an oversized frame fails with WindowOversize
/// rather than allocating its window.
pub fn zstdWindowLen(input: *std.Io.Reader) u32 {
    const fallback = std.compress.zstd.default_window_len;
    // Every zstd frame header has at least the magic, the frame header
    // descriptor, and (unless single-segment) a window descriptor.
    const head = input.peek(6) catch return fallback;
    if (std.mem.readInt(u32, head[0..4], .little) != 0xFD2FB528) return fallback;
    const descriptor = head[4];
    // Bits 1-0 are the dictionary id flag: the decompressor rejects
    // dictionaries, so their frames need no sizing.
    if (descriptor & 0b11 != 0) return fallback;
    if (descriptor & 0b100000 == 0) {
        // A window descriptor byte follows: 5 exponent bits and 3 mantissa
        // bits give the window size, per RFC 8878.
        const exponent = head[5] >> 3;
        const mantissa = head[5] & 0b111;
        const base = @as(u64, 1) << @intCast(10 + exponent);
        return zstdWindowOrFallback(base + (base / 8) * mantissa, fallback);
    }
    // A single-segment frame's window is its content size, whose field is 1,
    // 2, 4, or 8 bytes wide, chosen by bits 7-6 of the descriptor. (A
    // dictionary id would sit between the descriptor and this field, but
    // dictionary frames returned above.)
    const width: usize = @as(usize, 1) << @intCast(descriptor >> 6);
    const hdr = input.peek(5 + width) catch return fallback;
    const raw: u64 = switch (width) {
        1 => hdr[5],
        2 => std.mem.readInt(u16, hdr[5..7], .little),
        4 => std.mem.readInt(u32, hdr[5..9], .little),
        else => std.mem.readInt(u64, hdr[5..13], .little),
    };
    // A 2-byte field encodes values 256..65791: the offset 256 is added.
    const size = if (width == 2) raw + 256 else raw;
    return zstdWindowOrFallback(size, fallback);
}

/// zstdWindowOrFallback casts a decoded window size to the buffer size to
/// allocate: the window itself when it is within `zstd_max_window`, the
/// library default otherwise.
fn zstdWindowOrFallback(size: u64, fallback: u32) u32 {
    if (size > zstd_max_window) return fallback;
    return @intCast(size);
}

// Inflater decompresses the payload of one of the supported formats from a
// reader. It is initialized in place with `start`, because the decompressors
// hold pointers into its own state; an Inflater must not be moved after start.
const Inflater = struct {
    format: CompressionFormat,
    input: *std.Io.Reader,
    alloc: std.mem.Allocator = undefined,
    gzip: std.compress.flate.Decompress = undefined,
    xz: std.compress.xz.Decompress = undefined,
    zstd: std.compress.zstd.Decompress = undefined,
    gzip_buf: [64 * 1024]u8 = undefined,
    zstd_buf: ?[]u8 = null,

    // start selects the decompressor for `format` over `input`; `NONE` leaves
    // the input uncompressed.
    fn start(self: *Inflater, alloc: std.mem.Allocator, input: *std.Io.Reader, format: CompressionFormat) !void {
        self.format = format;
        self.input = input;
        self.alloc = alloc;
        switch (format) {
            .NONE => {},
            .GZIP => self.gzip = std.compress.flate.Decompress.init(input, .gzip, &self.gzip_buf),
            .XZ => {
                const buf = try alloc.alloc(u8, 64 * 1024);
                self.xz = std.compress.xz.Decompress.init(input, alloc, buf) catch |err| {
                    // init only takes ownership of the buffer on success.
                    alloc.free(buf);
                    return err;
                };
            },
            .ZSTD => {
                // Reader-based zstd decompression needs the sliding window
                // buffered between the input and the decompressed reader; the
                // frame header is probed first so a frame with a window
                // larger than the library default gets a big enough buffer.
                const window_len = zstdWindowLen(input);
                const buf = try alloc.alloc(u8, window_len + std.compress.zstd.block_size_max);
                self.zstd = std.compress.zstd.Decompress.init(input, buf, .{ .window_len = window_len });
                self.zstd_buf = buf;
            },
        }
    }

    // reader is the stream of decompressed bytes (the input itself for NONE).
    fn reader(self: *Inflater) *std.Io.Reader {
        return switch (self.format) {
            .NONE => self.input,
            .GZIP => &self.gzip.reader,
            .XZ => &self.xz.reader,
            .ZSTD => &self.zstd.reader,
        };
    }

    fn deinit(self: *Inflater) void {
        switch (self.format) {
            .XZ => self.xz.deinit(),
            .ZSTD => if (self.zstd_buf) |buf| self.alloc.free(buf),
            else => {},
        }
    }
};

// extractTar expands a tar archive into a wantfs writer, returning the
// resulting Segment. `compression` names the tar payload's compression: GZIP
// (.tar.gz), XZ (.tar.xz), ZSTD (.tar.zst), or NONE (plain tar). The payload
// streams through the decompressor; it is never buffered whole.
pub fn extractTar(jc: *sys.Ctx, archive: []const u8, compression: CompressionFormat) !wantfs.Segment {
    var in = std.Io.Reader.fixed(archive);
    var inflater: Inflater = undefined;
    try inflater.start(jc.allocator, &in, compression);
    defer inflater.deinit();
    var w = wantfs.UnorderedWriter.init(jc.allocator, jc.store.wo());
    defer w.deinit();
    var names = std.heap.ArenaAllocator.init(jc.allocator);
    defer names.deinit();
    try expandTarInto(jc, inflater.reader(), &w, names.allocator(), false);
    return try w.flush(jc.io);
}

// expandTar iterates the tar stream on `reader` into an UnorderedWriter and
// returns the resulting Segment.
fn expandTar(jc: *sys.Ctx, reader: *std.Io.Reader) !wantfs.Segment {
    // Tar entries arrive in archive (walk) order, not byte order, so the
    // UnorderedWriter buffers them and flushes in sorted key order.
    var w = wantfs.UnorderedWriter.init(jc.allocator, jc.store.wo());
    defer w.deinit();

    // UnorderedWriter borrows paths until flush, but the tar iterator reuses
    // its name buffer, so each name is copied into an arena that outlives the
    // flush.
    var names = std.heap.ArenaAllocator.init(jc.allocator);
    defer names.deinit();

    try expandTarInto(jc, reader, &w, names.allocator(), false);
    return try w.flush(jc.io);
}

// expandTarInto adds one tar stream's entries to `w`. When skip_root_dot is
// set, entries at the archive root whose names begin with '.' (Alpine's apk
// control metadata: .PKGINFO, signatures, install scripts) are skipped.
fn expandTarInto(
    jc: *sys.Ctx,
    reader: *std.Io.Reader,
    w: *wantfs.UnorderedWriter,
    names: std.mem.Allocator,
    skip_root_dot: bool,
) !void {
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.tar.Iterator.init(reader, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    while (try it.next()) |file| {
        // Tar names may carry a leading "./" (Alpine's minirootfs uses it).
        // Normalize it away so the stored paths match the rest of wantfs
        // ("bin/sh", not "./bin/sh"). Directories keep their trailing slash:
        // directories are stored with one (see wantfs.comparePaths), so a
        // directory's entry sorts immediately before its children. A name
        // that is only slashes is the archive root, and is skipped.
        var trimmed = file.name;
        while (std.mem.startsWith(u8, trimmed, "./")) trimmed = trimmed[2..];
        if (trimmed.len == 0 or std.mem.trim(u8, trimmed, "/").len == 0) continue;
        if (skip_root_dot and trimmed[0] == '.' and
            std.mem.indexOfScalar(u8, trimmed, '/') == null) continue;
        switch (file.kind) {
            .file => {
                const name = try names.dupe(u8, trimmed);
                var fbuf = std.Io.Writer.Allocating.init(jc.allocator);
                defer fbuf.deinit();
                try it.streamRemaining(file, &fbuf.writer);
                const data = try fbuf.toOwnedSlice();
                defer jc.allocator.free(data);
                try w.putFile(jc.io, name, file.mode, data);
            },
            // Tar directory entries often carry only permission bits, so tag
            // them with the directory type bits as well; materialize and
            // want.ls can tell directories by either. Some tars omit the
            // trailing slash, so add it when missing.
            .directory => {
                const name = if (std.mem.endsWith(u8, trimmed, "/"))
                    try names.dupe(u8, trimmed)
                else
                    try std.fmt.allocPrint(names, "{s}/", .{trimmed});
                try w.startFile(jc.io, name, 0o040000 | (file.mode & 0o7777));
            },
            // A symlink is stored as a regular file with the symlink type bits
            // set and the link target as its contents (wantfs.porting), so
            // distro rootfs tarballs (Alpine's /bin/sh and applet links, the
            // musl loader) materialize with their symlinks intact. The target
            // is duped into the names arena, which outlives the flush.
            .sym_link => {
                const name = try names.dupe(u8, trimmed);
                const target = try names.dupe(u8, file.link_name);
                try w.putFile(jc.io, name, 0o120000 | (file.mode & 0o777), target);
            },
        }
    }
}

// extractApk expands an Alpine .apk package. An apk is a sequence of
// concatenated gzip members, each wrapping a tar segment (signature, control
// metadata, payload), with POSIX PAX headers carrying per-entry attributes.
// The root control metadata entries are not installed into the tree. The
// members are decompressed in order into one UnorderedWriter; the gzip
// decompressor stops at each member's footer, leaving the fixed reader
// positioned at the next member.
pub fn extractApk(jc: *sys.Ctx, archive: []const u8) !wantfs.Segment {
    var w = wantfs.UnorderedWriter.init(jc.allocator, jc.store.wo());
    defer w.deinit();

    var names = std.heap.ArenaAllocator.init(jc.allocator);
    defer names.deinit();

    var in = std.Io.Reader.fixed(archive);
    var scratch: [512]u8 = undefined;
    var member: usize = 0;
    while (in.seek < archive.len) {
        // Each member is an independent gzip stream. A non-gzip tail is a
        // malformed package, not another empty member.
        const head = try in.peek(2);
        if (head.len < 2 or head[0] != 0x1f or head[1] != 0x8b) return error.BadApkMember;
        var flate_buf: [64 * 1024]u8 = undefined;
        var dec = std.compress.flate.Decompress.init(&in, .gzip, &flate_buf);
        try expandTarInto(jc, &dec.reader, &w, names.allocator(), true);
        // Drain the rest of the decompressed member (tar end padding) so the
        // gzip footer is consumed and `in.seek` lands on the next member.
        var disc = std.Io.Writer.Discarding.init(&scratch);
        _ = try dec.reader.streamRemaining(&disc.writer);
        member += 1;
        if (in.seek >= archive.len) break;
    }
    if (member == 0) return error.EmptyApk;
    return try w.flush(jc.io);
}

// extractDeb expands a Debian binary package (.deb) into a wantfs tree. A
// .deb is an ar archive whose `data.tar.*` member holds the filesystem tree;
// `compression` names the member's compression (the ar container itself is
// never compressed). ar members are 60-byte headers: name (16), mtime (12),
// uid (6), gid (6), mode (8), size (10), then a "`\n" terminator, with member
// data padded to an even offset.
fn extractDeb(jc: *sys.Ctx, archive: []const u8, compression: CompressionFormat) !wantfs.Segment {
    const magic = "!<arch>\n";
    if (archive.len < magic.len or !std.mem.eql(u8, archive[0..magic.len], magic))
        return error.NotADebArchive;

    var off: usize = magic.len;
    while (off + 60 <= archive.len) {
        const header = archive[off..][0..60];
        if (!std.mem.eql(u8, header[58..60], "`\n")) return error.BadDebHeader;
        const size = std.fmt.parseInt(usize, std.mem.trim(u8, header[48..58], " "), 10) catch
            return error.BadDebHeader;
        const name = std.mem.trimEnd(u8, std.mem.trim(u8, header[0..16], " "), "/");
        const data_start = off + 60;
        const data_end = data_start + size;
        if (data_end > archive.len) return error.TruncatedDebMember;
        if (std.mem.startsWith(u8, name, "data.tar")) {
            return extractTar(jc, archive[data_start..data_end], compression);
        }
        off = data_end + (size & 1);
    }
    return error.NoDataMember;
}

// extractZip expands a zip archive into a wantfs writer, returning the
// resulting Segment. std.zip requires random access, so the archive is
// streamed (decompressing per `compression`) to a temporary file in the job
// directory.
fn extractZip(jc: *sys.Ctx, archive: []const u8, compression: CompressionFormat) !wantfs.Segment {
    const job_dir = try jc.dir();
    var out = try job_dir.createFile(jc.io, "download.zip", .{});
    defer out.close(jc.io);
    var out_buf: [64 * 1024]u8 = undefined;
    var out_writer = std.Io.File.Writer.init(out, jc.io, &out_buf);

    var in = std.Io.Reader.fixed(archive);
    var inflater: Inflater = undefined;
    try inflater.start(jc.allocator, &in, compression);
    defer inflater.deinit();
    _ = try inflater.reader().streamRemaining(&out_writer.interface);
    try out_writer.interface.flush();

    var file = try job_dir.openFile(jc.io, "download.zip", .{});
    defer file.close(jc.io);

    var fr_buf: [64 * 1024]u8 = undefined;
    var fr = std.Io.File.Reader.init(file, jc.io, &fr_buf);

    var it = try std.zip.Iterator.init(&fr);

    var w = wantfs.UnorderedWriter.init(jc.allocator, jc.store.wo());
    defer w.deinit();

    // UnorderedWriter borrows paths until flush, but extractZipEntry reads each
    // name into a reused buffer, so names are copied into an arena that
    // outlives the flush.
    var names = std.heap.ArenaAllocator.init(jc.allocator);
    defer names.deinit();

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (try it.next()) |entry| {
        try extractZipEntry(jc, &fr, &w, names.allocator(), entry, &name_buf);
    }
    return try w.flush(jc.io);
}

fn extractZipEntry(
    jc: *sys.Ctx,
    fr: *std.Io.File.Reader,
    w: *wantfs.UnorderedWriter,
    names: std.mem.Allocator,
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
    // The name buffer is reused for the next entry, so copy the path into the
    // caller's arena before handing it to the writer.
    const path = try names.dupe(u8, filename);

    const local_data_offset = blk: {
        try fr.seekTo(entry.file_offset);
        const lh = try fr.interface.takeStruct(std.zip.LocalFileHeader, .little);
        if (!std.mem.eql(u8, &lh.signature, &std.zip.local_file_header_sig)) return error.ZipBadFileOffset;
        if (lh.filename_len != entry.filename_len) return error.ZipMismatchFilenameLen;
        break :blk @as(u64, lh.filename_len) + @as(u64, lh.extra_len);
    };
    const data_offset = entry.file_offset + @sizeOf(std.zip.LocalFileHeader) + local_data_offset;
    try fr.seekTo(data_offset);

    if (path.len > 0 and path[path.len - 1] == '/') {
        // Directory entries have no content. The trailing slash is the stored
        // form of a directory (see wantfs.comparePaths), so it is kept.
        try w.startFile(jc.io, path, 0o040755);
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
    try w.putFile(jc.io, path, 0o100644, data);
}

// randomOrder returns a random permutation of [0, n). Both the URL a chunk
// is assigned to and the order full-body GETs are tried in vary between
// attempts, so no mirror is always picked first.
fn randomOrder(jc: *sys.Ctx, n: usize) ![]usize {
    const order = try jc.allocator.alloc(usize, n);
    for (order, 0..) |*o, i| o.* = i;
    var i = n;
    while (i > 1) {
        i -= 1;
        var r: u64 = undefined;
        jc.io.random(std.mem.asBytes(&r));
        const j = @as(usize, @intCast(r % (i + 1)));
        std.mem.swap(usize, &order[i], &order[j]);
    }
    return order;
}

// downloadMatching downloads from `urls` until one of them matches `expected`
// hash, streaming the content into wantfs and returning the imported Segment
// (error.NoUrlMatchesHash if none match). `compression` is the compression the
// downloaded payload is in; the hash covers the downloaded bytes and the
// decompressed bytes are what lands in wantfs.
//
// With more than one URL the file is first tried as a parallel chunked
// download: the size comes from a HEAD request, byte ranges are assigned to
// the URLs round-robin, and the chunks are fetched concurrently on small-stack
// threads and stitched together in order. Servers that reject HEAD or ignore
// range requests, and chunk failures or hash mismatches, fall back to
// full-body GETs tried in random order. A compressed payload skips the
// parallel path, whose raw chunk sink cannot feed a streaming decompressor.
fn downloadMatching(
    jc: *sys.Ctx,
    prog: *TransferState,
    urls: [][]const u8,
    expected: stores.CID,
    algo: HashAlgo,
    compression: CompressionFormat,
) !wantfs.Segment {
    const order = try randomOrder(jc, urls.len);
    defer jc.allocator.free(order);

    if (compression == .NONE and urls.len > 1) {
        const parallel: ?wantfs.Segment = switch (algo) {
            .SHA1 => try parallelFile(Sha1, jc, prog, urls, order, expected, .{}),
            .SHA256 => try parallelFile(sha2.Sha256, jc, prog, urls, order, expected, .{}),
            .BLAKE3 => try parallelFile(Blake3, jc, prog, urls, order, expected, .{ .key = blake3_salt }),
        };
        if (parallel) |root| return root;
        // The parallel attempt was discarded: its bytes are already removed
        // from the count, and the full-body path learns its own total.
        prog.setTotal(0);
    }

    var connect_io = connect_timeout.wrap(jc.io);
    var client = std.http.Client{
        .allocator = jc.allocator,
        .io = connect_io.io(),
    };
    defer client.deinit();

    // Full-body GETs as the fallback (and as the only path with one URL),
    // in random order. A failed URL is recorded and the next one is tried; if
    // none matches, the last failure (or NoUrlMatchesHash when every URL
    // answered but served other bytes) is reported.
    var last_err: ?anyerror = null;
    for (order) |i| {
        const url = urls[i];

        const attempt = switch (algo) {
            .SHA1 => streamMatching(Sha1, jc, prog, &client, url, expected, .{}, compression),
            .SHA256 => streamMatching(sha2.Sha256, jc, prog, &client, url, expected, .{}, compression),
            .BLAKE3 => streamMatching(Blake3, jc, prog, &client, url, expected, .{ .key = blake3_salt }, compression),
        };

        const root = attempt catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => |e| {
                warn("download: {s}: {s}", .{ url, @errorName(e) });
                last_err = e;
                continue;
            },
        };
        if (root) |rb| return rb;
    }
    if (last_err) |err| return err;
    return error.NoUrlMatchesHash;
}

// streamMatching parses one URL and runs the full-body GET path for it.
fn streamMatching(
    comptime H: type,
    jc: *sys.Ctx,
    prog: *TransferState,
    client: *std.http.Client,
    url: []const u8,
    expected: stores.CID,
    init_opts: H.Options,
    compression: CompressionFormat,
) !?wantfs.Segment {
    const uri = std.Uri.parse(url) catch return null;
    return streamFile(H, jc, prog, client, uri, expected, init_opts, compression);
}

// Chunk is one byte range of a file together with the first URL (as a
// position in the attempt's random order) to serve it. Chunks are stitched
// back together in index order.
const Chunk = struct {
    first: usize,
    start: u64,
    len: usize,
};

// ChunkReq is the work item handed to one chunk-fetch task. `urls` is the
// task's URL list, `order` a random permutation of its indices, and `live` a
// per-URL flag a task clears when a URL turns out not to serve ranges (or
// fails outright), so later chunks skip it. `alloc` owns the returned buffer.
const ChunkReq = struct {
    client: *std.http.Client,
    urls: [][]const u8,
    order: []const usize,
    live: []std.atomic.Value(bool),
    first: usize,
    start: u64,
    len: usize,
    alloc: std.mem.Allocator,
};

// ChunkConsumer receives stitched chunks in file order while the parallel
// fetch is in flight. `data` is borrowed only for the call.
const ChunkConsumer = struct {
    ctx: *anyopaque,
    consume: *const fn (ctx: *anyopaque, data: []const u8) anyerror!void,
};

// HashedConsumer folds each chunk into a running hash before handing it to
// the wrapped consumer.
fn HashedConsumer(comptime H: type) type {
    return struct {
        hasher: *H,
        inner: ChunkConsumer,

        fn consume(ctx: *anyopaque, data: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.hasher.update(data);
            try self.inner.consume(self.inner.ctx, data);
        }
    };
}

// probeContentLength HEADs every URL concurrently and returns the first
// usable identity-encoded content-length, or null when none answers with one.
// Racing the probes keeps one slow or hung mirror from stalling the download
// behind it; the remaining probes are canceled as soon as one answers.
fn probeContentLength(
    jc: *sys.Ctx,
    io: std.Io,
    client: *std.http.Client,
    urls: [][]const u8,
    order: []const usize,
) !?u64 {
    const HeadOutcome = struct {
        url: []const u8,
        len: ?u64 = null,
        err: ?anyerror = null,
    };
    const U = union(enum) { probe: HeadOutcome };
    const ProbeReq = struct {
        client: *std.http.Client,
        url: []const u8,

        fn run(req: @This()) HeadOutcome {
            const len = headContentLength(req.client, req.url) catch |err| {
                return .{ .url = req.url, .err = err };
            };
            return .{ .url = req.url, .len = len };
        }
    };

    const buffer = try jc.allocator.alloc(U, urls.len);
    defer jc.allocator.free(buffer);

    var select = std.Io.Select(U).init(io, buffer);
    // The outcome values own no resources, so any probes still running when
    // this returns (including one hung on an unresponsive mirror) are
    // discarded after cancelation.
    defer select.cancelDiscard();
    for (order) |i| {
        try select.concurrent(.probe, ProbeReq.run, .{ProbeReq{ .client = client, .url = urls[i] }});
    }

    var found: ?u64 = null;
    var remaining = urls.len;
    while (remaining > 0) : (remaining -= 1) {
        const got = try select.await();
        const outcome = switch (got) {
            .probe => |p| p,
        };
        if (outcome.len) |len| {
            found = len;
            break;
        }
        if (outcome.err) |err| {
            warn("download: HEAD {s}: {s}", .{ outcome.url, @errorName(err) });
        }
    }
    return found;
}

// headContentLength issues a HEAD request and returns the content-length when
// the server answers OK with an identity encoding, or null when it does not.
fn headContentLength(client: *std.http.Client, url: []const u8) !?u64 {
    const uri = std.Uri.parse(url) catch return null;
    var req = try client.request(.HEAD, uri, .{});
    defer req.deinit();
    try req.sendBodiless();

    var redirect_buf: [8 * 1024]u8 = undefined;
    const response = try req.receiveHead(&redirect_buf);
    if (response.head.status != .ok) return null;
    // A content coding would make byte offsets into the response body differ
    // from offsets into the file.
    if (response.head.content_encoding != .identity) return null;
    return response.head.content_length;
}

// chunkWorkers picks how many range requests to keep in flight: enough to
// exercise several URLs, no more than the logical CPU count, and never above
// max_chunk_workers.
fn chunkWorkers(chunk_count: usize) usize {
    const cpu = std.Thread.getCpuCount() catch max_chunk_workers;
    return @max(1, @min(chunk_count, @min(@max(cpu, 2), max_chunk_workers)));
}

// fetchChunk downloads one chunk, starting at `req.first` in the attempt's
// random URL order and moving to the next URL whenever one fails. A URL that
// ignores Range (answers 200), names the wrong range, or fails outright is
// marked not-live so the remaining chunks stop trying it. Only a chunk that
// no URL could serve reports an error, which makes the caller fall back to
// full-body GETs.
fn fetchChunk(req: ChunkReq) anyerror![]u8 {
    var attempt: usize = 0;
    var last_err: ?anyerror = null;
    while (attempt < req.order.len) : (attempt += 1) {
        const url_index = req.order[(req.first + attempt) % req.order.len];
        if (!req.live[url_index].load(.acquire)) continue;
        const data = fetchRange(req.client, req.urls[url_index], req.start, req.len, req.alloc) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => |e| {
                req.live[url_index].store(false, .release);
                warn("download: range {s}: {s}; dropping URL", .{ req.urls[url_index], @errorName(e) });
                last_err = e;
                continue;
            },
        };
        return data;
    }
    return last_err orelse error.NoUrlSupportsRange;
}

// fetchRange downloads the byte range [start, start+len) from `url` and
// returns the owned bytes. A reused keep-alive connection may have been closed
// by the server (error.HttpConnectionClosing); the pool discards that
// connection on failure, so one retry opens a fresh one rather than blaming
// the URL.
fn fetchRange(
    client: *std.http.Client,
    url: []const u8,
    start: u64,
    len: usize,
    alloc: std.mem.Allocator,
) anyerror![]u8 {
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        return fetchRangeOnce(client, url, start, len, alloc) catch |err| {
            if (err == error.HttpConnectionClosing and attempts == 0) continue;
            return err;
        };
    }
}

// fetchRangeOnce is one attempt at fetchRange. It insists on a 206 response
// carrying exactly the requested range: a server that ignores Range (200) or
// answers with a different range reports error.RangeUnsupported.
fn fetchRangeOnce(
    client: *std.http.Client,
    url: []const u8,
    start: u64,
    len: usize,
    alloc: std.mem.Allocator,
) anyerror![]u8 {
    const uri = std.Uri.parse(url) catch return error.RangeUnsupported;
    var range_buf: [64]u8 = undefined;
    const end = start + @as(u64, @intCast(len)) - 1;
    const range = try std.fmt.bufPrint(&range_buf, "bytes={d}-{d}", .{ start, end });
    const headers = [_]std.http.Header{.{ .name = "range", .value = range }};

    var request = try client.request(.GET, uri, .{
        // Ask for no content coding: range offsets into a compressed
        // representation are not the file's offsets.
        .headers = .{ .accept_encoding = .omit },
        .extra_headers = &headers,
    });
    defer request.deinit();
    try request.sendBodiless();

    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try request.receiveHead(&redirect_buf);
    if (response.head.status != .partial_content) return error.RangeUnsupported;
    if (response.head.content_encoding != .identity) return error.RangeUnsupported;
    const n = response.head.content_length orelse return error.RangeUnsupported;
    if (n != @as(u64, @intCast(len))) return error.RangeUnsupported;
    if (!contentRangeMatches(response.head.bytes, start, end)) return error.RangeUnsupported;

    const data = try alloc.alloc(u8, len);
    errdefer alloc.free(data);
    var transfer_buf: [8 * 1024]u8 = undefined;
    const body = response.reader(&transfer_buf);
    body.readSliceAll(data) catch |err| switch (err) {
        // A protocol-level truncation has a specific body error; a plain
        // connection failure does not, so fall back to ReadFailed.
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        error.EndOfStream => return error.ShortBody,
    };
    return data;
}

// contentRangeMatches reports whether the response head's Content-Range
// header names exactly [start, end], so a 206 that describes some other range
// is never stitched into the file.
fn contentRangeMatches(head_bytes: []const u8, start: u64, end: u64) bool {
    var lines = std.mem.splitSequence(u8, head_bytes, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "content-range")) continue;
        var value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (!std.mem.startsWith(u8, value, "bytes ")) return false;
        value = value["bytes ".len..];
        const slash = std.mem.findScalar(u8, value, '/') orelse return false;
        const range = value[0..slash];
        const dash = std.mem.findScalar(u8, range, '-') orelse return false;
        const got_start = std.fmt.parseInt(u64, range[0..dash], 10) catch return false;
        const got_end = std.fmt.parseInt(u64, range[dash + 1 ..], 10) catch return false;
        return got_start == start and got_end == end;
    }
    return false;
}

// runChunks fetches `chunks` with up to `workers` range requests in flight and
// hands the bytes to `sink` in index order. Every chunk task is awaited or
// canceled before this returns, so no request outlives the call. `urls` and
// `order` are the attempt's URL list and its random permutation; `live` is the
// shared per-URL flag set that chunk tasks clear.
fn runChunks(
    jc: *sys.Ctx,
    prog: *TransferState,
    io: std.Io,
    client: *std.http.Client,
    urls: [][]const u8,
    order: []const usize,
    live: []std.atomic.Value(bool),
    chunks: []const Chunk,
    workers: usize,
    sink: ChunkConsumer,
) !u64 {
    var futures: [max_chunk_workers]std.Io.Future(anyerror![]u8) = undefined;
    var submitted: usize = 0;
    var consumed: usize = 0;
    var counted: u64 = 0;

    // On any failure (including one from the sink), cancel the requests that
    // are still in flight, free any that had already completed, and remove
    // the discarded attempt's bytes from the job's progress.
    errdefer {
        prog.sub(counted);
        var i = consumed;
        while (i < submitted) : (i += 1) {
            if (futures[i % workers].cancel(io)) |data| {
                jc.allocator.free(data);
            } else |_| {}
        }
    }

    while (consumed < chunks.len) {
        while (submitted < chunks.len and submitted - consumed < workers) {
            const chunk = chunks[submitted];
            futures[submitted % workers] = try std.Io.concurrent(io, fetchChunk, .{ChunkReq{
                .client = client,
                .urls = urls,
                .order = order,
                .live = live,
                .first = chunk.first,
                .start = chunk.start,
                .len = chunk.len,
                .alloc = jc.allocator,
            }});
            submitted += 1;
        }

        // Chunks complete out of order but are stitched in file order: the
        // window keeps at most `workers` chunk buffers alive, and each buffer
        // is freed as soon as the sink has consumed it.
        const data = futures[consumed % workers].await(io) catch |err| {
            const chunk = chunks[consumed];
            warn("download: chunk bytes {d}..{d}: {s}", .{
                chunk.start, chunk.start + chunk.len, @errorName(err),
            });
            return err;
        };
        consumed += 1;
        defer jc.allocator.free(data);
        try sink.consume(sink.ctx, data);
        // Only bytes the sink accepted count; a later failure removes them.
        counted += data.len;
        prog.add(data.len);
    }
    return counted;
}

// parallelAttempt tries to download the whole file as concurrent range
// requests, folding the chunks in order into `H` and passing them to `sink`.
// A URL that ignores Range or fails is dropped and the chunk retried on the
// next URL. It returns true only when the stitched content hashed to
// `expected`; false means the caller should fall back to full-body GETs (no
// URL allowed HEAD, no live URL could serve a chunk, or the bytes did not
// match). `urls` must have at least two entries.
fn parallelAttempt(
    comptime H: type,
    jc: *sys.Ctx,
    prog: *TransferState,
    urls: [][]const u8,
    order: []const usize,
    expected: stores.CID,
    init_opts: H.Options,
    sink: ChunkConsumer,
) !bool {
    // A dedicated Threaded instance runs the probes and chunk workers on
    // small stacks (the process-wide io's workers use the default 16 MiB). It
    // lives only for this attempt, so the fallback runs on the job's own io.
    // The concurrency limit covers a HEAD probe per URL plus the chunk window.
    var threaded = std.Io.Threaded.init(jc.allocator, .{
        .stack_size = chunk_stack_size,
        .async_limit = .unlimited,
        .concurrent_limit = .limited(@max(max_chunk_workers, urls.len)),
    });
    defer threaded.deinit();
    const tio = threaded.io();

    // The chunk and probe requests run on the timeout io, but the select and
    // its tasks stay on the base tio.
    var connect_io = connect_timeout.wrap(tio);
    var client = std.http.Client{ .allocator = jc.allocator, .io = connect_io.io() };
    defer client.deinit();

    const total = probeContentLength(jc, tio, &client, urls, order) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => |e| {
            warn("download: parallel probe: {s}; falling back", .{@errorName(e)});
            return false;
        },
    } orelse {
        warn("download: no URL supports HEAD; falling back", .{});
        return false;
    };

    const chunk_count: usize = @intCast((total + chunk_size - 1) / chunk_size);
    std.log.info("download: {d} bytes from {d} urls in {d} chunks", .{ total, urls.len, chunk_count });
    prog.setTotal(total);

    // live marks the URLs that can still serve ranges. A chunk that finds its
    // URL ignoring Range clears the flag and retries the next one, so one bad
    // mirror does not sink the whole chunked attempt.
    const live = try jc.allocator.alloc(std.atomic.Value(bool), urls.len);
    defer jc.allocator.free(live);
    for (live) |*l| l.* = .init(true);

    const chunks = try jc.allocator.alloc(Chunk, chunk_count);
    defer jc.allocator.free(chunks);
    for (chunks, 0..) |*chunk, i| {
        const start = @as(u64, @intCast(i)) * chunk_size;
        chunk.* = .{
            .first = i % urls.len,
            .start = start,
            .len = @intCast(@min(chunk_size, total - start)),
        };
        // At WANT_LOG_LEVEL=info this lists which URL each range starts on, so
        // the mirror distribution is visible while developing; a range that
        // fails is retried on the next live URL and logged when dropped.
        std.log.info("download: chunk {d}/{d} bytes {d}..{d} <- {s}", .{
            i + 1, chunk_count, chunk.start, chunk.start + chunk.len, urls[order[chunk.first]],
        });
    }

    var hasher = H.init(init_opts);
    var hashed = HashedConsumer(H){ .hasher = &hasher, .inner = sink };
    const consumed = runChunks(jc, prog, tio, &client, urls, order, live, chunks, chunkWorkers(chunks.len), .{
        .ctx = &hashed,
        .consume = HashedConsumer(H).consume,
    }) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => |e| {
            warn("download: parallel fetch: {s}; falling back", .{@errorName(e)});
            return false;
        },
    };

    if (@as(stores.CID, @bitCast(finalDigest(H, &hasher))) == expected) return true;
    // The stitched bytes are not the payload: discard the attempt's count
    // before the caller falls back to the full-body path.
    prog.sub(consumed);
    return false;
}

// parallelFile attempts the multi-URL chunked download of one file, streaming
// the stitched bytes into wantfs. It returns the imported Segment when the
// content matches `expected`, or null when the caller should fall back.
fn parallelFile(
    comptime H: type,
    jc: *sys.Ctx,
    prog: *TransferState,
    urls: [][]const u8,
    order: []const usize,
    expected: stores.CID,
    init_opts: H.Options,
) !?wantfs.Segment {
    var w = try wantfs.Writer.init(jc.allocator, jc.store.wo());
    defer w.deinit();
    try w.startFile(jc.io, "", 0o100644);

    const Sink = struct {
        writer: *wantfs.Writer,
        jc: *sys.Ctx,

        fn consume(ctx: *anyopaque, data: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.writer.appendData(self.jc.io, data);
        }
    };
    var sink = Sink{ .writer = &w, .jc = jc };
    if (!try parallelAttempt(H, jc, prog, urls, order, expected, init_opts, .{
        .ctx = &sink,
        .consume = Sink.consume,
    })) return null;
    return try (try w.flush(jc.io)).clone(jc.allocator);
}

// parallelBytes attempts the multi-URL chunked download of one file into
// memory. It returns the stitched (hash-verified) bytes, or null when the
// caller should fall back.
fn parallelBytes(
    comptime H: type,
    jc: *sys.Ctx,
    prog: *TransferState,
    urls: [][]const u8,
    order: []const usize,
    expected: stores.CID,
    init_opts: H.Options,
) !?[]u8 {
    var out = std.Io.Writer.Allocating.init(jc.allocator);
    defer out.deinit();

    const Sink = struct {
        writer: *std.Io.Writer,

        fn consume(ctx: *anyopaque, data: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.writer.writeAll(data);
        }
    };
    var sink = Sink{ .writer = &out.writer };
    if (!try parallelAttempt(H, jc, prog, urls, order, expected, init_opts, .{
        .ctx = &sink,
        .consume = Sink.consume,
    })) return null;
    return try out.toOwnedSlice();
}

// streamFile downloads `uri` and streams the response body into wantfs while a
// `Reader.Hashed` middleware computes its running hash. `compression` is the
// payload's own compression; the body streams through the decompressor, so the
// hash still covers the downloaded bytes. It returns the imported Segment if
// the body's digest matches `expected`, otherwise null.
fn streamFile(
    comptime H: type,
    jc: *sys.Ctx,
    prog: *TransferState,
    client: *std.http.Client,
    uri: std.Uri,
    expected: stores.CID,
    init_opts: H.Options,
    compression: CompressionFormat,
) !?wantfs.Segment {
    var req = try client.request(.GET, uri, .{});
    defer req.deinit();

    try req.sendBodiless();
    var redirect_buf: [8192]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    if (response.head.status != .ok) return null;
    // The count tracks the body this attempt reads; a compressed transfer's
    // content-length describes different bytes, so only an identity encoding
    // can name the total.
    prog.setTotal(if (response.head.content_encoding == .identity) response.head.content_length orelse 0 else 0);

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

    // Count the body this attempt reads, so a discarded attempt (a hash
    // mismatch, a read failure) can remove its bytes again.
    var counted: u64 = 0;
    var count_buf: [8192]u8 = undefined;
    var counted_body = Counted.init(body, prog, &counted, &count_buf);
    errdefer prog.sub(counted);

    const hstate = H.init(init_opts);
    var hash_buf: [8192]u8 = undefined;
    var hashed = std.Io.Reader.hashed(&counted_body.reader, hstate, &hash_buf);

    var inflater: Inflater = undefined;
    try inflater.start(jc.allocator, &hashed.reader, compression);
    defer inflater.deinit();

    const root = try wantfs.importStream(jc.allocator, jc.io, jc.store.wo(), inflater.reader());

    // A decompressor stops at the end of its compressed stream, which may
    // leave trailing bytes (stream padding, a further frame); drain them
    // through the hasher so the digest covers the whole downloaded payload.
    // For `NONE` the import consumed the body, so this is a no-op.
    _ = hashed.reader.discardRemaining() catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => |e| return e,
    };

    if (@as(stores.CID, @bitCast(finalDigest(H, &hashed.hasher))) != expected) {
        // The bytes were received but are not the payload: they do not count.
        prog.sub(counted);
        return null;
    }
    return root;
}

// digestMatches reports whether `data` hashes to `expected` under `algo`.
fn digestMatches(algo: HashAlgo, data: []const u8, expected: stores.CID) bool {
    return switch (algo) {
        .SHA1 => hashMatches(Sha1, .{}, data, expected),
        .SHA256 => hashMatches(sha2.Sha256, .{}, data, expected),
        .BLAKE3 => hashMatches(Blake3, .{ .key = blake3_salt }, data, expected),
    };
}

// hashMatches hashes `data` with H and compares the digest to `expected`.
fn hashMatches(comptime H: type, init_opts: H.Options, data: []const u8, expected: stores.CID) bool {
    var hasher = H.init(init_opts);
    hasher.update(data);
    return @as(stores.CID, @bitCast(finalDigest(H, &hasher))) == expected;
}

// finalDigest returns the 32-byte content-address of a finished hash: the
// digest in the leading bytes, zero-padded when the algorithm is narrower
// (SHA1's 20 bytes fill the front, the shape looksLikeSHA1 recognizes).
fn finalDigest(comptime H: type, hasher: *H) [32]u8 {
    var digest: [H.digest_length]u8 = undefined;
    hasher.final(&digest);
    var out: [32]u8 = @splat(0);
    @memcpy(out[0..H.digest_length], &digest);
    return out;
}
