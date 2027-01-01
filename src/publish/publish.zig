//! publish.zig implements a small HTTP "volume": a server that exposes a
//! content-addressed store together with a root cell, and a client that can
//! pull a volume's root and every blob it depends on into a local store.
//!
//! The wire shape is deliberately minimal:
//!
//!   GET /0            the root cell's bytes
//!   GET /b/<hex-cid>  the blob addressed by <hex-cid>, or 404
//!   HEAD /b/<hex-cid> the same, without a body
//!
//! `HTTPVolumeClient` renders a `stores.RO` view over that HTTP surface, so the
//! existing `myc` sync machinery can walk a pulled value and copy each blob it
//! references into a destination store, one GET per blob.

const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const wantfs = @import("wantfs");

const httpvol = @import("httpvol.zig");
pub const HTTPVolumeServer = httpvol.Server;
pub const HTTPVolumeClient = httpvol.Client;

/// isHttpUrl reports whether `url` names an HTTP(S) volume endpoint rather
/// than a local directory.
fn isHttpUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "http://") or std.mem.startsWith(u8, url, "https://");
}

/// pull retrieves the volume at `url` into `dst` and returns its root cell.
/// An `http://` or `https://` URL is an HTTPVolumeServer; anything else is a
/// local directory laid out like its routes ("0" plus "b/<hex-cid>").
pub fn pull(io: std.Io, a: std.mem.Allocator, dst: stores.WO, url: []const u8) !myc.AnyValue {
    if (isHttpUrl(url)) {
        var hc = std.http.Client{ .allocator = a, .io = io };
        defer hc.deinit();
        return pullHttp(&hc, a, url, dst);
    }
    var dir = try std.Io.Dir.cwd().openDir(io, url, .{});
    defer dir.close(io);
    return pullDir(io, a, dir, dst);
}

/// pullHttp is the HTTP-volume half of pull: fetch the root cell, parse it,
/// and sync the value's closure from the remote store into `dst`.
fn pullHttp(hc: *std.http.Client, a: std.mem.Allocator, url: []const u8, dst: stores.WO) !myc.AnyValue {
    const io = hc.io;
    var client = HTTPVolumeClient.init(hc, url);

    const cell = try client.loadAlloc(io, a);
    defer a.free(cell);

    const av = try parseAnyValue(cell);
    try av.sync(io, a, client.ro(), dst);
    return av;
}

/// parseAnyValue decodes the canonical byte image of an AnyValue from a root
/// cell. The cell is exactly ANY_VALUE_BYTES long; anything shorter is not an
/// AnyValue.
fn parseAnyValue(cell: []const u8) !myc.AnyValue {
    if (cell.len < myc.ANY_VALUE_BYTES) return error.ShortAnyValue;
    var av: myc.AnyValue = undefined;
    @memcpy(myc.asBytes(myc.AnyValue, &av), cell[0..myc.ANY_VALUE_BYTES]);
    return av;
}

/// DirVolume is a read-only store backed by a local volume directory: "0"
/// holds the root cell and "b/<hex-cid>" holds each blob. It is the local
/// counterpart of HTTPVolumeClient's remote store.
const DirVolume = struct {
    dir: std.Io.Dir,
    a: std.mem.Allocator,

    fn ro(self: *DirVolume) stores.RO {
        return .{ .ptr = self, .getFn = get, .hashFn = stores.hash, .existsFn = exists };
    }

    fn get(ptr: *anyopaque, io: std.Io, cid: stores.CID, buf: []u8) anyerror!u32 {
        const self: *DirVolume = @ptrCast(@alignCast(ptr));
        const path = blobPath(cid);
        const bytes = self.dir.readFileAlloc(io, &path, self.a, .limited(stores.MAX_BLOB_SIZE)) catch |err| switch (err) {
            error.FileNotFound => return error.BlobNotFound,
            error.StreamTooLong => return error.ShortBuffer,
            else => return err,
        };
        defer self.a.free(bytes);
        if (bytes.len > buf.len) return error.ShortBuffer;
        @memcpy(buf[0..bytes.len], bytes);
        return @intCast(bytes.len);
    }

    fn exists(ptr: *anyopaque, io: std.Io, cids: []const stores.CID, dst: *stores.BitSet) anyerror!void {
        const self: *DirVolume = @ptrCast(@alignCast(ptr));
        for (cids, 0..) |cid, i| {
            const path = blobPath(cid);
            _ = self.dir.statFile(io, &path, .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    dst.setValue(i, false);
                    continue;
                },
                else => return err,
            };
            dst.setValue(i, true);
        }
    }
};

/// pullDir loads a volume stored as a local directory laid out like the HTTP
/// surface: "0" is the root cell and "b/<hex-cid>" the blobs. The cell is
/// parsed as an AnyValue and its closure is copied into `dst` from the
/// directory, verifying every content address.
fn pullDir(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir, dst: stores.WO) !myc.AnyValue {
    const cell = try dir.readFileAlloc(io, "0", a, .limited(4096));
    defer a.free(cell);
    const av = try parseAnyValue(cell);
    var vol = DirVolume{ .dir = dir, .a = a };
    try av.sync(io, a, vol.ro(), dst);
    return av;
}

/// blob_path_len is the length of a blob's manifest path: "b/" plus 64 hex
/// digits.
const blob_path_len = 2 + 64;

/// blobPath renders "b/<hex-cid>".
fn blobPath(cid: stores.CID) [blob_path_len]u8 {
    var hex: [64]u8 = undefined;
    _ = stores.cidToHex(cid, &hex);
    var out: [blob_path_len]u8 = undefined;
    @memcpy(out[0..2], "b/");
    @memcpy(out[2..], &hex);
    return out;
}

/// FSWriter builds a wantfs.Root manifest from a myc.AnyValue: the tree holds
/// the AnyValue's canonical byte image as the file "0", and every blob the
/// value's closure reaches as a "b/<hex-cid>" file whose content is an extent
/// referencing the blob in the writer's store. The store receives the value
/// and its blobs from `src`.
///
/// The AnyValue is never interpreted: its bytes go straight into the tree,
/// matching the volume's HTTP "/0" cell byte for byte, and the blob files
/// mirror its "/b/<hex-cid>" routes.
///
/// The writer allocates its temporary `b/<hex-cid>` paths and the returned
/// Root's paths from the allocator passed to `init`, so use an arena (the
/// executor passes the job arena) and free it once the Root is no longer used.
pub const FSWriter = struct {
    w: wantfs.UnorderedWriter,

    pub fn init(a: std.mem.Allocator, dst: stores.WO) !FSWriter {
        return .{ .w = wantfs.UnorderedWriter.init(a, dst) };
    }

    pub fn deinit(self: *FSWriter) void {
        self.w.deinit();
        self.* = undefined;
    }

    /// wo exposes the writer as the stores.WO that av.sync writes through:
    /// posts land in the writer's store and, the first time a blob is seen, a
    /// "b/<hex-cid>" extent file is added to the manifest. exists mirrors the
    /// manifest (the UnorderedWriter's btree), not the store, so av.sync does
    /// not short-circuit a value whose blobs are already local.
    fn wo(self: *FSWriter) stores.WO {
        return .{ .ptr = self, .postFn = postBlob, .hashFn = stores.hash, .existsFn = existsBlob };
    }

    fn postBlob(ptr: *anyopaque, io: std.Io, key: stores.CID, data: []const []const u8) anyerror!stores.CID {
        const self: *FSWriter = @ptrCast(@alignCast(ptr));
        const cid = try self.w.dst.postv(io, key, data);
        const built = blobPath(cid);
        if (self.w.pathExists(io, &built)) return cid;
        var n: u32 = 0;
        for (data) |part| n += @intCast(part.len);
        // UnorderedWriter borrows the path until flush, so copy it into the
        // caller's allocator (the job arena).
        const path = try self.w.allocator.dupe(u8, &built);
        try self.w.startFile(io, path, 0o100644);
        if (n > 0) {
            try self.w.push(io, .{
                .key = .{ .path = path, .end_at = n },
                .value = .{ .extent = .{ .ref = cid, .len = n } },
            });
        }
        return cid;
    }

    fn existsBlob(ptr: *anyopaque, io: std.Io, cids: []const stores.CID, dst: *stores.BitSet) anyerror!void {
        const self: *FSWriter = @ptrCast(@alignCast(ptr));
        for (cids, 0..) |cid, i| {
            const path = blobPath(cid);
            dst.setValue(i, self.w.pathExists(io, &path));
        }
    }

    /// pull copies the value `av` names (and every blob it references) from
    /// `src` into the writer's store, writes `av`'s canonical bytes as the file
    /// "0", and writes each pulled blob as a "b/<hex-cid>" extent file. It
    /// returns the resulting Root.
    pub fn pull(self: *FSWriter, io: std.Io, src: stores.RO, av: myc.AnyValue) !wantfs.Root {
        const a = self.w.allocator;

        // Pull the closure; posts go through this writer's WO, which adds each
        // blob as a "b/<hex-cid>" extent file. UnorderedWriter sorts on flush.
        try av.sync(io, a, src, self.wo());

        // A Root's first key is the empty path: record the root directory
        // explicitly, the way gitport.zig does, so flush can be a Root.
        try self.w.startFile(io, "", 0o040755);
        var x = av;
        try self.w.putFile(io, "0", 0o100644, myc.asBytes(myc.AnyValue, &x));

        return (try self.w.flush(io)).asRoot();
    }
};

test "FSWriter writes an AnyValue cell and its blobs to a Root manifest" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var origin = stores.Mem.init(alloc);
    defer origin.deinit();

    const text = "cell payload\n";
    const str = try myc.String.init(io, origin.wo(), text);
    const av = try myc.AnyValue.init(myc.String, io, origin.wo(), str);

    // The destination starts empty: av's value and every blob it references
    // must travel from the origin into it.
    var dst = stores.Mem.init(alloc);
    defer dst.deinit();

    var fsw_arena = std.heap.ArenaAllocator.init(alloc);
    defer fsw_arena.deinit();
    var fsw = try FSWriter.init(fsw_arena.allocator(), dst.wo());
    defer fsw.deinit();

    const root = try fsw.pull(io, origin.ro(), av);

    // "0" holds av's canonical byte image, exactly as the volume serves it.
    var x = av;
    const expected = myc.asBytes(myc.AnyValue, &x);
    const cell = try wantfs.readFileAlloc(io, alloc, dst.ro(), root.segment(), "0");
    defer alloc.free(cell);
    try std.testing.expectEqualSlices(u8, expected, cell);

    // The string's data blob is listed as a b/<hex> file and reads back.
    const run_path = blobPath(str.ref.cid);
    const run = try wantfs.readFileAlloc(io, alloc, dst.ro(), root.segment(), &run_path);
    defer alloc.free(run);
    try std.testing.expectEqualStrings(text, run);

    // The value and run blobs are in the destination store.
    try std.testing.expect(try dst.ro().existsAll(io, &.{ av.ref.cid, str.ref.cid }));
}

test "FSWriter writes an HTTP-pulled cell and blobs to a Root manifest" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var origin = stores.Mem.init(alloc);
    defer origin.deinit();

    const str = try myc.String.init(io, origin.wo(), "hello over http\n");
    const origin_av = try myc.AnyValue.init(myc.String, io, origin.wo(), str);
    var cell_root = origin_av;
    const cell: []const u8 = myc.asBytes(myc.AnyValue, &cell_root);
    const volume = HTTPVolumeServer.init(origin.ro(), cell);

    var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var fut = try io.concurrent(HTTPVolumeServer.serveListener, .{ volume, io, alloc, &listener });
    defer _ = fut.cancel(io) catch {};

    var dst = stores.Mem.init(alloc);
    defer dst.deinit();
    var hc = std.http.Client{ .allocator = alloc, .io = io };
    defer hc.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var client = HTTPVolumeClient.init(&hc, url);

    // Fetch the cell over HTTP. Its value and data blobs are still only on
    // the server, so FSWriter reads them through the client RO.
    const bytes = try client.loadAlloc(io, alloc);
    defer alloc.free(bytes);
    const av = try parseAnyValue(bytes);

    var fsw_arena = std.heap.ArenaAllocator.init(alloc);
    defer fsw_arena.deinit();
    var fsw = try FSWriter.init(fsw_arena.allocator(), dst.wo());
    defer fsw.deinit();
    const root = try fsw.pull(io, client.ro(), av);

    const got = try wantfs.readFileAlloc(io, alloc, dst.ro(), root.segment(), "0");
    defer alloc.free(got);
    try std.testing.expectEqualSlices(u8, bytes, got);

    // The pulled string's data blob is listed and readable from the manifest.
    const pulled = try av.unwrap(myc.String, io, dst.ro());
    const run_path = blobPath(pulled.ref.cid);
    const run = try wantfs.readFileAlloc(io, alloc, dst.ro(), root.segment(), &run_path);
    defer alloc.free(run);
    try std.testing.expectEqualStrings("hello over http\n", run);
}

test "pullDir loads a volume laid out as a local directory" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var origin = stores.Mem.init(alloc);
    defer origin.deinit();

    const text = "local volume\n";
    const str = try myc.String.init(io, origin.wo(), text);
    const av = try myc.AnyValue.init(myc.String, io, origin.wo(), str);

    // Build the volume manifest in a second store, then write it to a
    // directory as "0" plus "b/<hex-cid>" files.
    var man = stores.Mem.init(alloc);
    defer man.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var fsw = try FSWriter.init(arena.allocator(), man.wo());
    defer fsw.deinit();
    const root = try fsw.pull(io, origin.ro(), av);

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try wantfs.materialize(io, alloc, man.ro(), root.segment(), tmp.dir);

    var dst = stores.Mem.init(alloc);
    defer dst.deinit();
    var dir = try tmp.dir.openDir(io, ".", .{});
    defer dir.close(io);
    const got = try pullDir(io, alloc, dir, dst.wo());
    try std.testing.expectEqual(av.fingerprint(), got.fingerprint());

    const pulled = try got.unwrap(myc.String, io, dst.ro());
    const run = try pulled.loadRun(io, alloc, dst.ro());
    defer alloc.free(run.items);
    try std.testing.expectEqualStrings(text, run.items);
}

test "pull retrieves a root cell and its blobs over http" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // The server side: a store holding a small value and a root cell that
    // names it.
    var origin = stores.Mem.init(alloc);
    defer origin.deinit();

    const text = "hello, volume\n";
    const str = try myc.String.init(io, origin.wo(), text);
    var root = try myc.AnyValue.init(myc.String, io, origin.wo(), str);
    const cell: []const u8 = myc.asBytes(myc.AnyValue, &root);

    const volume = HTTPVolumeServer.init(origin.ro(), cell);

    var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var fut = try io.concurrent(HTTPVolumeServer.serveListener, .{ volume, io, alloc, &listener });
    defer _ = fut.cancel(io) catch {};

    // The client side: a fresh destination store, so every blob has to travel
    // over HTTP.
    var dst = stores.Mem.init(alloc);
    defer dst.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});

    const pulled = try pull(io, alloc, dst.wo(), url);

    // The pulled root carries the same type and value as the origin root.
    try std.testing.expectEqual(root.fingerprint(), pulled.fingerprint());

    // The value is readable out of the destination store, which proves the
    // list data blob and its type closure were fetched over HTTP.
    const got = try pulled.unwrap(myc.String, io, dst.ro());
    const run = try got.loadRun(io, alloc, dst.ro());
    defer alloc.free(run.items);
    try std.testing.expectEqualStrings(text, run.items);

    // The root value blob and the string's run blob both landed in dst.
    try std.testing.expect(try dst.ro().existsAll(io, &.{ root.ref.cid, str.ref.cid }));
}

test "server answers 404 for an absent blob and 400 for a malformed cid" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var origin = stores.Mem.init(alloc);
    defer origin.deinit();

    var root = try myc.AnyValue.init(u32, io, origin.wo(), 42);
    const cell: []const u8 = myc.asBytes(myc.AnyValue, &root);
    const volume = HTTPVolumeServer.init(origin.ro(), cell);

    var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var fut = try io.concurrent(HTTPVolumeServer.serveListener, .{ volume, io, alloc, &listener });
    defer _ = fut.cancel(io) catch {};

    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var c = HTTPVolumeClient.init(&client, url);

    // A blob the store holds is served, and the client reads exactly its
    // bytes (the u32 value payload is four bytes).
    var buf: [256]u8 = undefined;
    const n = try c.get(io, root.ref.cid, &buf);
    try std.testing.expectEqual(@as(u32, 4), n);

    var masks: [1]stores.BitSet.MaskInt = .{0};
    var bits = stores.BitSet{ .bit_length = 1, .masks = &masks };
    try c.exists(io, &.{root.ref.cid}, &bits);
    try std.testing.expect(bits.isSet(0));

    // A well-formed cid the store does not hold is a 404, which the client
    // reports as BlobNotFound.
    const absent = stores.hash(0, "absent");
    try std.testing.expectError(error.BlobNotFound, c.get(io, absent, &buf));
    try c.exists(io, &.{absent}, &bits);
    try std.testing.expect(!bits.isSet(0));

    // A path that is not a 64-hex cid is a 400.
    var bad_buf: [96]u8 = undefined;
    const bad_url = try std.fmt.bufPrint(&bad_buf, "http://127.0.0.1:{d}/b/nothex", .{port});
    var req = try client.request(.GET, try std.Uri.parse(bad_url), .{});
    defer req.deinit();
    try req.sendBodiless();
    var redirect_buf: [8 * 1024]u8 = undefined;
    const res = try req.receiveHead(&redirect_buf);
    try std.testing.expectEqual(.bad_request, res.head.status);

    // The root cell is at "/0"; the bare root is not a route.
    var root_buf: [64]u8 = undefined;
    const root_url = try std.fmt.bufPrint(&root_buf, "http://127.0.0.1:{d}/0", .{port});
    var root_req = try client.request(.GET, try std.Uri.parse(root_url), .{});
    defer root_req.deinit();
    try root_req.sendBodiless();
    var root_redirect: [8 * 1024]u8 = undefined;
    const root_res = try root_req.receiveHead(&root_redirect);
    try std.testing.expectEqual(.ok, root_res.head.status);

    var slash_buf: [64]u8 = undefined;
    const slash_url = try std.fmt.bufPrint(&slash_buf, "http://127.0.0.1:{d}/", .{port});
    var slash_req = try client.request(.GET, try std.Uri.parse(slash_url), .{});
    defer slash_req.deinit();
    try slash_req.sendBodiless();
    var slash_redirect: [8 * 1024]u8 = undefined;
    const slash_res = try slash_req.receiveHead(&slash_redirect);
    try std.testing.expectEqual(.not_found, slash_res.head.status);
}
