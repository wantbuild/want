//! store_bench isolates the System's blob Store (src/sys/store.zig) so the
//! LMDB cutoff and the tier-probe strategy can be measured directly.
//!
//! Run with `zig build store-bench -Doptimize=ReleaseFast`. It builds a
//! throwaway store, posts blobs of assorted sizes at several cutoffs, then times
//! `Store.get` for each LookupStrategy on the LMDB-resident blobs, the
//! FS-resident blobs, and misses. The in-memory LRU is disabled (budget 0) so
//! every get reaches a persistent tier; otherwise the first read would serve
//! every later one. A Debug build is dominated by BLAKE3 (unoptimized keyed
//! hashing is ~90x slower), which swamps the FS I/O being measured, so use a
//! release mode for meaningful numbers.
//!
//! The numbers this prints chose the production default in
//! `Store.strategy`; if the workload shifts, re-run it and revisit that line.

const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");
const stores = @import("stores");
const lmdb = @import("lmdb");
const store_mod = @import("store.zig");

const Store = store_mod.Store;
const LookupStrategy = store_mod.LookupStrategy;

const sizes = [_]usize{ 64, 512, 4096, 16384, 65536, 262144, 1048576 };
const copies = 8;
const cutoffs = [_]usize{ 0, 512, 4096, 65536, 1 << 20, 1 << 22 };
/// measure_ns is the per-measurement time budget. A measurement loops over its
/// CID set until this much time has passed, so the per-get number is an
/// average over many iterations regardless of blob size.
const measure_ns: i96 = 200_000_000;

const Group = struct {
    lmdb: std.ArrayList(stores.CID),
    fs: std.ArrayList(stores.CID),
    misses: std.ArrayList(stores.CID),
};

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa_state.deinit();
    const alloc = gpa_state.allocator();

    const rt = try zio.Runtime.init(alloc, .{
        .executors = .auto,
        .enable_main_executor = false,
    });
    defer rt.deinit();
    const io = rt.io();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const bench_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/store-bench-{x}", .{nonce});
    const cwd = std.Io.Dir.cwd();
    var root = try cwd.createDirPathOpen(io, bench_path, .{ .open_options = .{ .iterate = true } });
    defer {
        root.close(io);
        cwd.deleteTree(io, bench_path) catch {};
    }

    try root.createDirPath(io, "blob");

    try root.createDirPath(io, "lmdb");
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = try std.Io.Dir.realPath(root, io, &real_buf);
    var lmdb_path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const lmdb_path = try std.fmt.bufPrint(&lmdb_path_buf, "{s}/lmdb", .{real_buf[0..real_len]});
    lmdb_path_buf[lmdb_path.len] = 0;
    const env = try lmdb.Environment.init(@ptrCast(lmdb_path_buf[0..].ptr), .{
        .max_dbs = 4,
        .map_size = 1 << 30,
        .no_sync = true,
    });
    defer env.deinit();

    // Scratch big enough for the largest blob we read.
    const buf = try alloc.alloc(u8, stores.MAX_BLOB_SIZE);
    defer alloc.free(buf);

    const strategies = [_]LookupStrategy{ .lmdb_first, .fs_first, .concurrent };
    std.debug.print("blob store benchmark [{s}] (LRU disabled, {d} ns budget/measurement)\n", .{ @tagName(builtin.mode), measure_ns });
    std.debug.print("sizes={any} copies={d}\n\n", .{ sizes, copies });

    for (cutoffs) |cutoff| {
        // Each Store owns (and deinit closes) its filesystem dir handle, so open
        // a fresh handle per iteration rather than sharing one.
        const blob_dir = try root.openDir(io, "blob", .{});
        var store = try Store.init(alloc, io, blob_dir, env, cutoff);
        store.link();
        store.setMaxCacheBytes(io, 0);

        var group = Group{
            .lmdb = std.ArrayList(stores.CID).empty,
            .fs = std.ArrayList(stores.CID).empty,
            .misses = std.ArrayList(stores.CID).empty,
        };
        defer group.lmdb.deinit(alloc);
        defer group.fs.deinit(alloc);
        defer group.misses.deinit(alloc);

        // Populate: `copies` distinct blobs per size, tagged so repeated runs
        // over different cutoffs get distinct content and CIDs.
        for (sizes, 0..) |size, si| {
            for (0..copies) |c| {
                const seed: usize = cutoff *% 7 + si * 131 + c;
                const data = try alloc.alloc(u8, size);
                defer alloc.free(data);
                fill(data, seed);
                const key: stores.CID = @intCast(seed);
                const cid = try store.post(io, key, data);
                if (try inLmdb(io, &store, cid)) {
                    try group.lmdb.append(alloc, cid);
                } else {
                    try group.fs.append(alloc, cid);
                }
            }
        }
        for (0..16) |i| try group.misses.append(alloc, 0xDEAD_0000 + i);

        std.debug.print("cutoff={d:<8} lmdb_blobs={d:<4} fs_blobs={d}\n", .{
            cutoff, group.lmdb.items.len, group.fs.items.len,
        });
        const groups = [_]struct { name: []const u8, cids: []const stores.CID }{
            .{ .name = "lmdb", .cids = group.lmdb.items },
            .{ .name = "fs", .cids = group.fs.items },
            .{ .name = "miss", .cids = group.misses.items },
        };
        for (groups) |label| {
            std.debug.print("  {s:<5}", .{label.name});
            for (strategies) |strat| {
                const r = try measure(io, &store, label.cids, buf, strat);
                const per = if (r.ops == 0) 0 else @divTrunc(r.ns, @as(i96, @intCast(r.ops)));
                std.debug.print("  {s:<11}={d:>8} ns", .{ @tagName(strat), per });
            }
            std.debug.print("\n", .{});
        }
        std.debug.print("  in-memory bytes after run: {d}\n\n", .{store.cache.bytes});

        store.deinit(io);
    }

    // FSStore in isolation. cutoff 0 sends every post to the filesystem and
    // fs_only never probes LMDB, so these numbers are the FS tier alone. The
    // files were just written, so this is the warm page-cache case.
    {
        const blob_dir = try root.openDir(io, "blob", .{});
        var store = try Store.init(alloc, io, blob_dir, env, 0);
        store.link();
        defer store.deinit(io);
        store.setMaxCacheBytes(io, 0);

        std.debug.print("FSStore-only (cutoff=0, fs_only; warm page cache)\n", .{});
        std.debug.print("  {s:>9}  {s:>12}  {s:>10}\n", .{ "size", "post ns/op", "get ns/op" });
        for (sizes) |size| {
            var cids = std.ArrayList(stores.CID).empty;
            defer cids.deinit(alloc);
            const data = try alloc.alloc(u8, size);
            defer alloc.free(data);

            fill(data, size);
            const pstart = std.Io.Timestamp.now(io, .awake);
            for (0..copies) |c| {
                // Vary one byte so each post is unique without paying a full
                // refill inside the timed region.
                data[0] = @truncate(c);
                const seed: usize = size *% 1009 + c;
                const cid = try store.post(io, @intCast(seed), data);
                try cids.append(alloc, cid);
            }
            const pns = std.Io.Timestamp.now(io, .awake).nanoseconds - pstart.nanoseconds;

            const r = try measure(io, &store, cids.items, buf, .fs_only);
            const gper = if (r.ops == 0) 0 else @divTrunc(r.ns, @as(i96, @intCast(r.ops)));
            std.debug.print("  {d:>9}  {d:>12}  {d:>10}\n", .{
                size, @divTrunc(pns, @as(i96, @intCast(copies))), gper,
            });
        }
        std.debug.print("\n", .{});
    }
}

fn inLmdb(io: std.Io, store: *Store, cid: stores.CID) !bool {
    _ = io;
    var key: [32]u8 = @bitCast(cid);
    const txn = try lmdb.Transaction.init(store.db.env, .{ .mode = .ReadOnly });
    defer txn.abort();
    const db = lmdb.Database{ .txn = txn, .dbi = store.db.dbi };
    return (try db.get(&key)) != null;
}

const MeasureResult = struct { ops: usize, ns: i96 };

fn measure(
    io: std.Io,
    store: *Store,
    cids: []const stores.CID,
    buf: []u8,
    strat: LookupStrategy,
) !MeasureResult {
    store.strategy = strat;
    store.clearCache(io);
    if (cids.len == 0) return .{ .ops = 0, .ns = 0 };
    const start = std.Io.Timestamp.now(io, .awake);
    var ops: usize = 0;
    while (true) {
        for (cids) |cid| {
            _ = store.get(io, cid, buf) catch {};
            ops += 1;
        }
        const elapsed = std.Io.Timestamp.now(io, .awake).nanoseconds - start.nanoseconds;
        if (elapsed >= measure_ns) return .{ .ops = ops, .ns = elapsed };
    }
}

fn fill(data: []u8, seed: usize) void {
    // Cheap deterministic content; only the size/CID matter to the benchmark.
    for (data, 0..) |*b, i| b.* = @truncate((seed *% 31 + i *% 7) ^ (i >> 8));
}
