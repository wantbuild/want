const std = @import("std");
const sys = @import("../../sys/root.zig");
const myc = @import("mycelium");
const stores = @import("stores");
const wantfs = @import("../../wantfs.zig");
const zigcelium = @import("zigcelium");

const sha2 = std.crypto.hash.sha2;
const Blake3 = std.crypto.hash.Blake3;

const blake3_salt = [_]u8{0} ** 32;

pub const URLTask = struct {
    /// each URL must have one of the following schemas
    /// http
    /// https
    urls: [][]const u8,
    /// hash is the hash of url
    hash: stores.CID,
    /// algo is the hash algorithm, sha256 and blake3 are supported
    algo: []const u8,
    expand: enum {
        none,
        unzip, // expands an unzip format archive into a wantfs filesystem.
    },
};

pub const Executor = struct {
    pub const op_names = [_][]const u8{
        "download.url",
    };

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myc.String)) !void {
        for (op_names) |name| {
            try out.append(try zigcelium.marshal([]const u8, io, s, name));
        }
    }

    pub fn exec(self: *Executor, jc: *sys.JobCtx, task: sys.Task) !myc.AnyValue {
        _ = self;
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{.{ "url", "download.url", URLTask }},
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .url => |t| try execURL(jc, t),
        };
    }

    /// execURL downloads from the URLs in order until one of them matches
    /// task.hash. The matching content is streamed into wantfs and its root is
    /// returned marshalled as an AnyValue. If no URL matches, an error is
    /// returned.
    pub fn execURL(jc: *sys.JobCtx, task: URLTask) !myc.AnyValue {
        var client = std.http.Client{
            .allocator = jc.allocator,
            .io = jc.io,
        };
        defer client.deinit();

        for (task.urls) |url| {
            const uri = std.Uri.parse(url) catch continue;

            const root = if (std.mem.eql(u8, task.algo, "blake3"))
                try streamURL(Blake3, jc, &client, uri, task.hash, .{ .key = blake3_salt })
            else if (std.mem.eql(u8, task.algo, "sha256"))
                try streamURL(sha2.Sha256, jc, &client, uri, task.hash, .{})
            else
                return error.UnsupportedAlgorithm;

            if (root) |rb| {
                return try zigcelium.makeAnyValue(wantfs.Root, jc.io, jc.store.wo(), rb);
            }
        }
        return error.NoUrlMatchesHash;
    }
};

// streamURL downloads `uri` and streams the response body into wantfs while a
// `Reader.Hashed` middleware computes its running hash. It returns the
// imported Root if the body's digest matches `expected`, otherwise null.
fn streamURL(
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