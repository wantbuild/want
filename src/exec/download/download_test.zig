const std = @import("std");
const sys = @import("../../sys/root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const wantfs = @import("../../wantfs.zig");
const download = @import("download.zig");

test "download executor advertises download.url op" {
    try std.testing.expectEqualStrings("download.url", download.Executor.op_names[0]);

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var ops = std.array_list.Managed(myc.String).init(alloc);
    defer ops.deinit();
    try download.Executor.ops(io, store.wo(), &ops);
    try std.testing.expectEqual(@as(usize, 1), ops.items.len);
}

test "system spawns download.url root job" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    // Point at the RFC 863 discard port on loopback: nothing listens there so
    // the connect fails without needing outbound network access. The task is
    // issued a zero hash so it can never match even if the connect somehow
    // succeeded.
    var urls = [_][]const u8{ "http://127.0.0.1:9/" };
    const url_task = download.URLTask{
        .urls = urls[0..],
        .hash = @as(stores.CID, 0),
        .algo = "blake3",
        .expand = .none,
    };

    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, "download.url");
    const input = try zmyc.makeAnyValue(download.URLTask, std.testing.io, wo, url_task);

    const task = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];

    const got = job.await();
    // The task must have been routed to the download executor (not the
    // UnknownOp fallthrough) and must fail because the URL is unreachable.
    if (got) |_| {
        return error.DownloadUnexpectedlySucceeded;
    } else |err| {
        try std.testing.expect(err != error.UnknownOp);
    }
}

test "download.url fetches go.mod from the pinned blobcache commit" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.init(std.testing.allocator, std.testing.io, tmp.dir);
    defer system.deinit();

    const rw = system.fsstore.rw();
    const wo = rw.wo();

    // Content-addressed download of the go.mod pinned at the commit below.
    // The expected hash is keyed BLAKE3 (zero key) of the raw file bytes at
    // that commit, matching the executor's blake3 scheme, so the download only
    // succeeds if the served bytes match exactly.
    const url = "https://raw.githubusercontent.com/blobcache/blobcache/fb7b9b698a178476b07d573d3083452d7e24a58d/go.mod";
    const expected_cid = cidFromHex("400d7219cd0f05cd5cac2a0d853c21bdfe850b3688f4d8f592800858d23278a0");

    var urls = [_][]const u8{ url };
    const url_task = download.URLTask{
        .urls = urls[0..],
        .hash = expected_cid,
        .algo = "blake3",
        .expand = .none,
    };

    const op_list = try zmyc.marshal([]const u8, std.testing.io, wo, "download.url");
    const input = try zmyc.makeAnyValue(download.URLTask, std.testing.io, wo, url_task);

    const task = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];

    const got = job.await() catch |err| {
        std.debug.print("download job failed: {s}\n", .{@errorName(err)});
        return err;
    };

    const root = try zmyc.unwrapAnyValue(wantfs.Root, std.testing.io, std.testing.allocator, rw.ro(), got);
    const content = try wantfs.readFile(std.testing.allocator, std.testing.io, rw.ro(), root);
    defer std.testing.allocator.free(content);

    // Re-hash the downloaded bytes and confirm they match the pinned file.
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(content, &digest, .{ .key = [_]u8{0} ** 32 });
    try std.testing.expectEqual(expected_cid, @as(stores.CID, @bitCast(digest)));
}

// cidFromHex parses a 64-character hex digest into a CID. The hex string
// lists digest bytes in order (as produced by the hash), so it round-trips
// through the same @bitCast the executor uses.
fn cidFromHex(comptime hex: []const u8) stores.CID {
    comptime {
        if (hex.len != 64) @compileError("expected 64 hex chars for a 256-bit CID");
    }
    var out: [32]u8 = undefined;
    inline for (0..32) |i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch unreachable;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch unreachable;
        out[i] = (hi << 4) | lo;
    }
    return @bitCast(out);
}