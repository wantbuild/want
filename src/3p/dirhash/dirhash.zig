//! dirhash defines hashes over directory trees: stable, content-based
//! fingerprints of a tree's file names and file contents, independent of how
//! the tree is stored on disk or in a wantfs segment.
//!
//! It is a Zig reimplementation of Go's
//! `golang.org/x/mod/sumdb/dirhash` (hash.go). The algorithm is the same as
//! Go's `Hash1`: for each file, hash its contents; build a summary with one
//! line per file, in ascending file-name order, of the form
//!
//!     <hex digest>  <name>\n
//!
//! (two spaces between digest and name), and hash the summary. The Go
//! spelling of the result is `"h1:" + base64(SHA-256(summary))`; the BLAKE3
//! variant hashes the same summary with BLAKE3 and returns the raw 32-byte
//! digest, which fits a `stores.CID` directly (see `Blake3`).
//!
//! The hash covers only names and contents, so changing the serialization of
//! the tree (e.g. the wantfs segment format) does not change the fingerprint.
const std = @import("std");

/// OpenFn opens the named file and returns its full contents, allocated with
/// `allocator`. The dirhash caller frees the returned slice with the same
/// allocator.
pub const OpenFn = *const fn (
    ctx: *anyopaque,
    allocator: std.mem.Allocator,
    name: []const u8,
) anyerror![]u8;

/// Sha256 is unkeyed SHA-256 with the init/update/final shape the generic
/// `hashFiles` needs. It is the inner and outer hash of Go's `Hash1`.
pub const Sha256 = struct {
    s: std.crypto.hash.sha2.Sha256 = undefined,

    pub const digest_length = std.crypto.hash.sha2.Sha256.digest_length;

    pub fn init() Sha256 {
        return .{ .s = std.crypto.hash.sha2.Sha256.init(.{}) };
    }

    pub fn update(self: *Sha256, data: []const u8) void {
        self.s.update(data);
    }

    pub fn final(self: *Sha256, out: *[digest_length]u8) void {
        self.s.final(out);
    }
};

/// Blake3 is unkeyed BLAKE3. It exposes the same init/update/final shape as
/// `Sha256`, so it can be used as the generic `hashFiles` algorithm. The
/// keyed variant is reserved for cache keys (`stores.hash`); a directory
/// fingerprint is a plain hash of names and contents and stays unkeyed.
pub const Blake3 = struct {
    s: std.crypto.hash.Blake3 = undefined,

    pub const digest_length = std.crypto.hash.Blake3.digest_length;

    pub fn init() Blake3 {
        return .{ .s = std.crypto.hash.Blake3.init(.{}) };
    }

    pub fn update(self: *Blake3, data: []const u8) void {
        self.s.update(data);
    }

    pub fn final(self: *Blake3, out: *[digest_length]u8) void {
        self.s.final(out);
    }
};

/// hashFiles sorts `files`, hashes each one's contents (streaming through the
/// algorithm `H`, a comptime type with `init`/`update`/`final`), and returns
/// the digest of the summary. It is the generic core of every dirhash
/// function here.
///
/// A file name containing a newline is rejected: the summary is line-based,
/// so such a name could not be represented unambiguously.
/// Entry pairs a file name with its already-computed content digest, the unit
/// `hashDigests` consumes.
pub fn Entry(comptime H: type) type {
    return struct {
        name: []const u8,
        digest: [H.digest_length]u8,
    };
}

pub fn hashFiles(
    comptime H: type,
    allocator: std.mem.Allocator,
    files: []const []const u8,
    open_ctx: *anyopaque,
    open: OpenFn,
) ![H.digest_length]u8 {
    const entries = try allocator.alloc(Entry(H), files.len);
    defer allocator.free(entries);
    for (files, 0..) |name, i| {
        if (std.mem.indexOfScalar(u8, name, '\n') != null) {
            return error.NewlineInFilename;
        }
        const data = try open(open_ctx, allocator, name);
        defer allocator.free(data);

        var inner = H.init();
        inner.update(data);
        var digest: [H.digest_length]u8 = undefined;
        inner.final(&digest);
        entries[i] = .{ .name = name, .digest = digest };
    }
    return hashDigests(H, allocator, entries);
}

/// hashDigests is `hashFiles` for a caller that already streamed each file's
/// content and holds its digest. It does not reopen anything, so a tree walked
/// in one pass can be hashed without a second per-file lookup. The summary is
/// identical to `hashFiles`: names in ascending order, one
/// `"<hex>  <name>\n"` line each, hashed with `H`.
pub fn hashDigests(
    comptime H: type,
    allocator: std.mem.Allocator,
    entries: []const Entry(H),
) ![H.digest_length]u8 {
    const sorted = try allocator.dupe(Entry(H), entries);
    defer allocator.free(sorted);
    std.mem.sort(Entry(H), sorted, {}, struct {
        fn lessThan(_: void, a: Entry(H), b: Entry(H)) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);

    var outer = H.init();
    for (sorted) |e| {
        if (std.mem.indexOfScalar(u8, e.name, '\n') != null) {
            return error.NewlineInFilename;
        }
        const hex = std.fmt.bytesToHex(e.digest, .lower);
        outer.update(&hex);
        outer.update("  ");
        outer.update(e.name);
        outer.update("\n");
    }

    var out: [H.digest_length]u8 = undefined;
    outer.final(&out);
    return out;
}

/// HASH1_PREFIX is the algorithm tag Go's Hash1 prepends to its digest.
pub const HASH1_PREFIX = "h1:";

/// hash1String renders a 32-byte digest the way Go's Hash1 does: `"h1:"`
/// followed by the standard base64 encoding of the digest.
pub fn hash1String(allocator: std.mem.Allocator, digest: [32]u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, HASH1_PREFIX.len + enc.calcSize(digest.len));
    @memcpy(out[0..HASH1_PREFIX.len], HASH1_PREFIX);
    _ = enc.encode(out[HASH1_PREFIX.len..], &digest);
    return out;
}

/// hash1 is Go's `Hash1`: SHA-256 over the summary, rendered as `"h1:"` plus
/// base64. The returned string is owned by the caller.
pub fn hash1(
    allocator: std.mem.Allocator,
    files: []const []const u8,
    open_ctx: *anyopaque,
    open: OpenFn,
) ![]u8 {
    const digest = try hashFiles(Sha256, allocator, files, open_ctx, open);
    return hash1String(allocator, digest);
}

/// freeFiles releases a file list returned by `dirFiles`: every name and the
/// list itself.
pub fn freeFiles(allocator: std.mem.Allocator, files: []const []const u8) void {
    for (files) |name| allocator.free(name);
    allocator.free(files);
}

/// dirFiles walks the directory tree rooted at `dir_path` and returns every
/// non-directory file's name, substituting `dir_path` with `prefix`. Names
/// always use forward slashes. The result and each name are owned by the
/// caller, who releases them with `freeFiles`.
///
/// The list is not sorted; `hashFiles` sorts a copy.
pub fn dirFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    prefix: []const u8,
) ![][]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    return dirFilesIn(allocator, io, dir, prefix);
}

/// dirFilesIn is `dirFiles` over an already-open directory handle.
fn dirFilesIn(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    prefix: []const u8,
) ![][]const u8 {
    var files = std.array_list.Managed([]const u8).init(allocator);
    errdefer {
        for (files.items) |name| allocator.free(name);
        files.deinit();
    }

    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const rel = try slashifyAlloc(allocator, entry.path);
        defer allocator.free(rel);
        try files.append(try joinName(allocator, prefix, rel));
    }
    return files.toOwnedSlice();
}

/// hashDir hashes the directory tree rooted at `dir_path`, replacing the
/// directory name with `prefix` in the hashed file names, using the comptime
/// algorithm `H`.
pub fn hashDir(
    comptime H: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    prefix: []const u8,
) ![H.digest_length]u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    const files = try dirFilesIn(allocator, io, dir, prefix);
    defer freeFiles(allocator, files);

    var ctx = DirOpenCtx{ .io = io, .dir = dir, .prefix = prefix };
    return hashFiles(H, allocator, files, &ctx, dirOpen);
}

/// hash1Dir is `hashDir` with Go's Hash1 (SHA-256 + "h1:" base64). The
/// returned string is owned by the caller.
pub fn hash1Dir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    prefix: []const u8,
) ![]u8 {
    const digest = try hashDir(Sha256, allocator, io, dir_path, prefix);
    return hash1String(allocator, digest);
}

/// DirOpenCtx is the `OpenFn` context for a host directory tree: the open
/// directory handle and the prefix every hashed name carries.
const DirOpenCtx = struct {
    io: std.Io,
    dir: std.Io.Dir,
    prefix: []const u8,
};

fn dirOpen(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror![]u8 {
    const self: *DirOpenCtx = @ptrCast(@alignCast(ctx));
    const rel = stripPrefix(self.prefix, name);
    return self.dir.readFileAlloc(self.io, rel, allocator, .unlimited);
}

/// stripPrefix removes `prefix` and any following separator from `name`,
/// recovering the path relative to the walked directory.
fn stripPrefix(prefix: []const u8, name: []const u8) []const u8 {
    if (prefix.len == 0) return name;
    if (!std.mem.startsWith(u8, name, prefix)) return name;
    return std.mem.trimStart(u8, name[prefix.len..], "/");
}

/// slashifyAlloc returns an owned copy of `path` with the platform separator
/// replaced by '/'.
fn slashifyAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, path);
    if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, out, std.fs.path.sep, '/');
    return out;
}

/// joinName joins a prefix and a relative path with a single '/', matching
/// Go's filepath.Join on the tree-relative names produced by dirhash.
fn joinName(allocator: std.mem.Allocator, prefix: []const u8, rel: []const u8) ![]const u8 {
    if (prefix.len == 0) return allocator.dupe(u8, rel);
    const sep: []const u8 = if (prefix[prefix.len - 1] == '/') "" else "/";
    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ prefix, sep, rel });
}

/// ZipEntry is the file-reading metadata HashZip needs from a zip central
/// directory entry.
const ZipEntry = struct {
    file_offset: u64,
    filename_len: u32,
    compression_method: std.zip.CompressionMethod,
    uncompressed_size: u64,
};

/// hashZip hashes the file content stored in the named zip archive. Only the
/// entry names and their contents are hashed; the encoding, compression
/// method, modification times, and other metadata are ignored.
///
/// std.zip needs random access, so the archive is read through a
/// `std.Io.File.Reader`.
pub fn hashZip(
    comptime H: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    zip_path: []const u8,
) ![H.digest_length]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, zip_path, .{});
    defer file.close(io);

    var fr_buf: [64 * 1024]u8 = undefined;
    var fr = std.Io.File.Reader.init(file, io, &fr_buf);

    // Names and the entry map live in an arena: the open callback looks up
    // each name, so the keys must outlive the hash.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var entries = std.StringHashMap(ZipEntry).init(aalloc);
    var names = std.array_list.Managed([]const u8).init(aalloc);

    var it = try std.zip.Iterator.init(&fr);
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (try it.next()) |entry| {
        const raw = try entry.getFilename(&fr, &name_buf, .{});
        const name = try aalloc.dupe(u8, raw);
        try entries.put(name, .{
            .file_offset = entry.file_offset,
            .filename_len = entry.filename_len,
            .compression_method = entry.compression_method,
            .uncompressed_size = entry.uncompressed_size,
        });
        try names.append(name);
    }

    var ctx = ZipOpenCtx{ .fr = &fr, .entries = &entries };
    return hashFiles(H, allocator, names.items, &ctx, zipOpen);
}

/// hash1Zip is `hashZip` with Go's Hash1 (SHA-256 + "h1:" base64). The
/// returned string is owned by the caller.
pub fn hash1Zip(
    allocator: std.mem.Allocator,
    io: std.Io,
    zip_path: []const u8,
) ![]u8 {
    const digest = try hashZip(Sha256, allocator, io, zip_path);
    return hash1String(allocator, digest);
}

const ZipOpenCtx = struct {
    fr: *std.Io.File.Reader,
    entries: *const std.StringHashMap(ZipEntry),
};

fn zipOpen(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror![]u8 {
    const self: *ZipOpenCtx = @ptrCast(@alignCast(ctx));
    const entry = self.entries.get(name) orelse return error.ZipEntryNotFound;
    return readZipEntry(self.fr, entry, allocator);
}

/// readZipEntry decompresses one stored or deflated zip entry into an owned
/// in-memory buffer.
fn readZipEntry(
    fr: *std.Io.File.Reader,
    entry: ZipEntry,
    allocator: std.mem.Allocator,
) ![]u8 {
    switch (entry.compression_method) {
        .store, .deflate => {},
        else => return error.UnsupportedCompressionMethod,
    }

    // Locate the entry's data: seek to the local header, read it to learn its
    // variable-length name and extra fields, then seek past them.
    try fr.seekTo(entry.file_offset);
    const lh = try fr.interface.takeStruct(std.zip.LocalFileHeader, .little);
    if (!std.mem.eql(u8, &lh.signature, &std.zip.local_file_header_sig)) {
        return error.ZipBadFileOffset;
    }
    if (lh.filename_len != entry.filename_len) return error.ZipMismatchFilenameLen;
    const data_offset = entry.file_offset + @sizeOf(std.zip.LocalFileHeader) +
        @as(u64, lh.filename_len) + @as(u64, lh.extra_len);
    try fr.seekTo(data_offset);

    var sink = std.Io.Writer.Allocating.init(allocator);
    errdefer sink.deinit();
    switch (entry.compression_method) {
        .store => try fr.interface.streamExact64(&sink.writer, entry.uncompressed_size),
        .deflate => {
            var flate_buf: [std.compress.flate.max_window_len]u8 = undefined;
            var dec = std.compress.flate.Decompress.init(&fr.interface, .raw, &flate_buf);
            try dec.reader.streamExact64(&sink.writer, entry.uncompressed_size);
        },
        else => unreachable,
    }
    return sink.toOwnedSlice();
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("dirhash_test.zig");
}
