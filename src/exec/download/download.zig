const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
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
    /// downloaded bytes. A spore program expresses it as a `@<64 hex>` CID
    /// literal, which marshals as an Array[Bit, 256] (stores.CID).
    hash: stores.CID,
    /// algo is the hash algorithm, sha256 and blake3 are supported.
    algo: []const u8,
};

/// ArchiveFormat is the archive container used by a tree payload. `deb` is a
/// Debian binary package: an ar archive wrapping a `data.tar.*` member.
pub const ArchiveFormat = enum {
    zip,
    tar,
    deb,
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

/// OCIImageTask pulls a container image from a Docker/OCI registry and
/// writes it into a wantfs filesystem, returning the resulting root tree.
///
/// `url` is the registry base URL including the /v2/ API path component, e.g.
/// "https://registry-1.docker.io/v2/". `repo` is the repository path, e.g.
/// "library/debian". The fetch URLs are formed as "{url}{repo}" plus the
/// manifests/blobs subpaths. `hash` is the digest of the image manifest (the
/// image id) and `algo` is the hash algorithm used to verify the manifest and
/// every blob against its content-address digest.
pub const OCIImageTask = struct {
    /// url is the registry base URL including the /v2/ API path component.
    /// schema must be http or https.
    url: []const u8,
    /// repo is the repository path component of the image, e.g. "library/debian".
    repo: []const u8,
    /// algo is the hash algorithm, sha256 and blake3 are supported.
    algo: []const u8,
    /// hash is the digest of the image manifest (the image id).
    hash: stores.CID,
};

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
/// with #unwrapAnyValue. The field order mirrors the spore stdlib's
/// `(#Product DownloadCtx AnyValue)`.
pub const CheckedInput = myc.Product(&.{ DownloadCtxM, myc.AnyValue });

/// CheckedTask runs a build-context callback that produces a filesystem and
/// verifies the result against `hash`. The callback is applied to
/// `Product[DownloadCtx, input]` with an internet capability port injected
/// into its context; the resulting filesystem must fingerprint to `hash`.
/// This lets a spore program implement a download whose output is audited
/// against a pinned content-address, with any inputs to the callback carried
/// as an opaque AnyValue.
pub const CheckedTask = struct {
    /// fs is a Proc from a `Product[DownloadCtx, input]` to a wantfs
    /// filesystem.
    fs: myc.Proc(CheckedInput, wantfs.MSegment),
    /// input is the AnyValue the callback receives alongside DownloadCtx. The
    /// executor treats it as opaque; the callback unwraps it to the shape it
    /// expects.
    input: myc.AnyValue,
    /// hash is the fingerprint (see myc.fingerprint) the returned filesystem
    /// must match.
    hash: stores.CID,
};

pub const Executor = struct {
    state_dir: std.Io.Dir,

    pub fn init(state_dir: std.Io.Dir) Executor {
        return .{ .state_dir = state_dir };
    }

    pub const op_names = [_][]const u8{
        "download.file",
        "download.tree",
        "download.oci_image",
        "download.checked",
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
                .{ "oci_image", "download.oci_image", OCIImageTask },
                .{ "checked", "download.checked", CheckedTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .file => |t| try execFile(jc, t),
            .tree => |t| try execTree(jc, t),
            .oci_image => |t| try execOciImage(jc, t),
            .checked => |t| try execChecked(jc, t),
        };
    }

    /// execFile downloads from the URLs in order until one of them matches
    /// task.hash. The matching content is streamed into wantfs and its root is
    /// returned marshalled as an AnyValue. If no URL matches, an error is
    /// returned.
    pub fn execFile(jc: *sys.JobCtx, task: FileTask) !sys.Result {
        const root = try downloadMatching(jc, task.urls, task.hash, task.algo);
        return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, jc.io, jc.store.wo(), root) } };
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

            const archive = downloadBytes(jc, &client, uri) catch |err| {
                std.log.warn("download.tree: {s}: {s}", .{ url, @errorName(err) });
                continue;
            };
            defer jc.allocator.free(archive);

            if (!try oci.algoMatches(archive, task.hash, task.algo)) {
                std.log.warn("download.tree: {s}: hash mismatch", .{url});
                continue;
            }

            const root = switch (task.format) {
                .tar => try extractTar(jc, archive),
                .zip => try extractZip(jc, archive),
                .deb => try extractDeb(jc, archive),
            };
            return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, jc.io, jc.store.wo(), root) } };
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
    /// digest under `task.algo` before being committed. The resulting Segment is
    /// returned marshalled as an AnyValue.
    pub fn execOciImage(jc: *sys.JobCtx, task: OCIImageTask) !sys.Result {
        // The registry repository base URL is the task URL (the registry host
        // including /v2/) with the repository path resolved into it.
        const base = try std.fmt.allocPrint(jc.allocator, "{s}{s}", .{ task.url, task.repo });
        defer jc.allocator.free(base);
        var reg = try oci.Registry.init(jc.allocator, jc.io, base, task.algo);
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

        var w = wantfs.Writer.init(jc.allocator, jc.store.wo());
        defer w.deinit();

        // Emit the layout directory entries first so materialize creates the
        // parent directories before the blobs below (paths are in strictly
        // increasing byte order: blobs < blobs/sha256 < blobs/sha256/<hex>).
        try w.startFile(jc.io, "blobs", 0o040000 | 0o755);
        try w.startFile(jc.io, "blobs/sha256", 0o040000 | 0o755);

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

        const root = try w.flush(jc.io);
        return .{ .ok = .{ .value = try exec_root.task_marshaller.makeAnyValue(wantfs.Segment, jc.io, jc.store.wo(), root) } };
    }

    /// execChecked applies the callback `task.fs` to
    /// `Product[DownloadCtx, task.input]` with an internet capability port
    /// injected into its context, then verifies that the returned filesystem
    /// fingerprints to `task.hash`.
    ///
    /// The callback is run as an mvm.apply child job. Its DownloadCtx carries
    /// only the two capabilities it is granted: the job system (so it can
    /// spawn/await download and container ops) and a freshly interned internet
    /// port. The internet port is dropped as soon as the child job has
    /// returned, so the capability cannot leak past this task. The child's
    /// result is the FS AnyValue itself; a fingerprint mismatch returns a
    /// Failure whose message carries the actual checksum (so the caller can
    /// update the pinned value) rather than a bare error.
    pub fn execChecked(jc: *sys.JobCtx, task: CheckedTask) !sys.Result {
        const io = jc.io;
        const wo = jc.store.wo();
        const system = jc.job.system;

        // Intern the internet capability. Drop it when the job returns (on
        // every path) so the token is deactivated rather than left in the
        // system's port table.
        const internet = try system.add_port(.{ .internet = {} });
        defer system.drop_port(internet);

        // The context carries the job system and internet, jobs first.
        const sys_token = try system.add_port(.sys);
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
            .op_name = try zigcelium.marshal([]const u8, io, wo, "mvm.apply"),
            .input = try exec_root.task_marshaller.makeAnyValue(exec_root.mvm.ApplyTask, io, wo, apply),
        };
        const id = try jc.spawn(apply_task, jc.limit());
        const child = try jc.job.getChild(id);
        try child.start();
        const res = try child.await();
        const got = switch (res) {
            .ok => |ok| ok.value,
            .err => return res,
        };

        // The apply result is already the callback's FS AnyValue; fingerprint
        // it in place and refuse to return anything that does not match. On a
        // mismatch, report the actual checksum in the Failure message so the
        // user can update the pinned value.
        const actual = got.fingerprint();
        if (actual != task.hash) {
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
        return .{ .ok = .{ .value = got } };
    }
};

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

// extractTar expands a (optionally compressed) tar archive into a wantfs
// writer, returning the resulting Segment. The archive container is detected by
// magic bytes: gzip (.tar.gz), xz (.tar.xz), zstd (.tar.zst), or a plain
// uncompressed tar.
pub fn extractTar(jc: *sys.JobCtx, archive: []const u8) !wantfs.Segment {
    // A compressed archive is decompressed in full into `plain` before the
    // tar iterator runs; an uncompressed tar passes `archive` through as-is.
    // Compression is detected by magic bytes: gzip (.tar.gz), xz (.tar.xz),
    // zstd (.tar.zst), or none (plain tar).
    const is_gzip = archive.len >= 2 and archive[0] == 0x1f and archive[1] == 0x8b;
    const is_xz = archive.len >= 6 and std.mem.eql(u8, archive[0..6], &.{ 0xfd, '7', 'z', 'X', 'Z', 0x00 });
    const is_zstd = archive.len >= 4 and std.mem.eql(u8, archive[0..4], &.{ 0x28, 0xb5, 0x2f, 0xfd });

    var plain: []const u8 = archive;
    var decompressed: ?[]u8 = null;
    defer if (decompressed) |d| jc.allocator.free(d);
    if (is_gzip or is_xz or is_zstd) {
        var in = std.Io.Reader.fixed(archive);
        var out = std.Io.Writer.Allocating.init(jc.allocator);
        defer out.deinit();
        if (is_gzip) {
            var gz_buf: [64 * 1024]u8 = undefined;
            var gz = std.compress.flate.Decompress.init(&in, .gzip, &gz_buf);
            _ = try gz.reader.streamRemaining(&out.writer);
        } else if (is_xz) {
            const xz_buf = try jc.allocator.alloc(u8, 64 * 1024);
            var xz = try std.compress.xz.Decompress.init(&in, jc.allocator, xz_buf);
            defer xz.deinit();
            _ = try xz.reader.streamRemaining(&out.writer);
        } else {
            var zstd = std.compress.zstd.Decompress.init(&in, &.{}, .{});
            _ = try zstd.reader.streamRemaining(&out.writer);
        }
        decompressed = try out.toOwnedSlice();
        plain = decompressed.?;
    }

    var tar_reader = std.Io.Reader.fixed(plain);

    // Tar entries arrive in archive (walk) order, not byte order, so the
    // UnorderedWriter buffers them and flushes in sorted key order.
    var w = wantfs.UnorderedWriter.init(jc.allocator, jc.store.wo());
    defer w.deinit();

    // UnorderedWriter borrows paths until flush, but the tar iterator reuses
    // its name buffer, so each name is copied into an arena that outlives the
    // flush.
    var names = std.heap.ArenaAllocator.init(jc.allocator);
    defer names.deinit();

    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it = std.tar.Iterator.init(&tar_reader, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    while (try it.next()) |file| {
        // Tar names may carry a leading "./" and directories a trailing "/"
        // (Alpine's minirootfs uses both). Normalize so the stored paths match
        // the rest of wantfs ("bin/sh", not "./bin/sh/"); the root "./" entry
        // trims to "" and is skipped.
        var trimmed = file.name;
        while (std.mem.startsWith(u8, trimmed, "./")) trimmed = trimmed[2..];
        while (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') {
            trimmed = trimmed[0 .. trimmed.len - 1];
        }
        if (trimmed.len == 0) continue;
        const name = try names.allocator().dupe(u8, trimmed);
        switch (file.kind) {
            .file => {
                var fbuf = std.Io.Writer.Allocating.init(jc.allocator);
                defer fbuf.deinit();
                try it.streamRemaining(file, &fbuf.writer);
                const data = try fbuf.toOwnedSlice();
                defer jc.allocator.free(data);
                try w.putFile(jc.io, name, file.mode, data);
            },
            // Tar directory entries often carry only permission bits, so tag
            // them with the directory type bits: materialize (and want.ls)
            // tell directories apart by the mode's type bits, and the stored
            // path has no trailing slash.
            .directory => try w.startFile(jc.io, name, 0o040000 | (file.mode & 0o7777)),
            // A symlink is stored as a regular file with the symlink type bits
            // set and the link target as its contents (wantfs.porting), so
            // distro rootfs tarballs (Alpine's /bin/sh and applet links, the
            // musl loader) materialize with their symlinks intact. The target
            // is duped into the names arena, which outlives the flush.
            .sym_link => {
                const target = try names.allocator().dupe(u8, file.link_name);
                try w.putFile(jc.io, name, 0o120000 | (file.mode & 0o777), target);
            },
        }
    }

    return w.flush(jc.io);
}

// extractDeb expands a Debian binary package (.deb) into a wantfs tree. A
// .deb is an ar archive whose `data.tar.*` member holds the filesystem tree;
// the member's own compression is detected by magic bytes (see extractTar).
// ar members are 60-byte headers: name (16), mtime (12), uid (6), gid (6),
// mode (8), size (10), then a "`\n" terminator, with member data padded to an
// even offset.
fn extractDeb(jc: *sys.JobCtx, archive: []const u8) !wantfs.Segment {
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
            return extractTar(jc, archive[data_start..data_end]);
        }
        off = data_end + (size & 1);
    }
    return error.NoDataMember;
}

// extractZip expands a zip archive into a wantfs writer, returning the
// resulting Segment. std.zip requires random access, so the archive is first
// written to a temporary file in the job directory.
fn extractZip(jc: *sys.JobCtx, archive: []const u8) !wantfs.Segment {
    try jc.job.dir.writeFile(jc.io, .{ .sub_path = "download.zip", .data = archive });
    var file = try jc.job.dir.openFile(jc.io, "download.zip", .{});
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
    return w.flush(jc.io);
}

fn extractZipEntry(
    jc: *sys.JobCtx,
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
        // Directory entries have no content. The trailing slash is preserved
        // so directory paths keep the archive's sorted byte order.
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

// downloadMatching downloads from `urls` in order until one of them matches
// `expected` hash, streaming the content into wantfs. It returns the imported
// Segment, or error.NoUrlMatchesHash if none match.
fn downloadMatching(
    jc: *sys.JobCtx,
    urls: [][]const u8,
    expected: stores.CID,
    algo: []const u8,
) !wantfs.Segment {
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
// imported Segment if the body's digest matches `expected`, otherwise null.
fn streamFile(
    comptime H: type,
    jc: *sys.JobCtx,
    client: *std.http.Client,
    uri: std.Uri,
    expected: stores.CID,
    init_opts: H.Options,
) !?wantfs.Segment {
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
