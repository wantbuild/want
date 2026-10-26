const std = @import("std");
const wantfs = @import("wantfs.zig");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const stores = @import("stores");
const lmdb = @import("lmdb");
const git = @import("git");

test "fs entries roundtrip through wire format" {
    const allocator = std.testing.allocator;

    const entries = [_]wantfs.Entry{
        .{
            .key = .{ .path = "alpha", .end_at = 0 },
            .value = .{ .info = .{ .mode = 0o100644 } },
        },
        .{
            .key = .{ .path = "alpha/child", .end_at = 0 },
            .value = .{ .info = .{ .mode = 0o040755 } },
        },
        .{
            .key = .{ .path = "beta", .end_at = 0 },
            .value = .{ .info = .{ .mode = 0o100755 } },
        },
        .{
            .key = .{ .path = "beta", .end_at = 3 },
            .value = .{ .extent = .{ .ref = .{ .cid = 0x1111 }, .len = 3 } },
        },
        .{
            .key = .{ .path = "beta", .end_at = 8 },
            .value = .{ .extent = .{ .ref = .{ .cid = 0x2222 }, .len = 5 } },
        },
    };

    const fs = wantfs.MemFS{ .entries = entries[0..] };

    const wire_entries = try allocator.alloc(wantfs.WireEntry, fs.entries.len);
    defer allocator.free(wire_entries);

    var prev = wantfs.Key{ .path = "", .end_at = 0 };
    for (fs.entries, 0..) |entry, i| {
        wire_entries[i] = entry.to_wire(prev);
        prev = entry.key;
    }

    const decoded_entries = try allocator.alloc(wantfs.Entry, wire_entries.len);
    defer allocator.free(decoded_entries);
    defer for (decoded_entries) |entry| allocator.free(entry.key.path);

    var decode_prev: ?wantfs.Key = null;
    for (wire_entries, 0..) |went, i| {
        decoded_entries[i] = try wantfs.Entry.from_wire(allocator, decode_prev, went);
        decode_prev = decoded_entries[i].key;
    }

    for (entries, 0..) |entry, i| {
        try std.testing.expectEqualStrings(entry.key.path, decoded_entries[i].key.path);
        try std.testing.expectEqual(entry.key.end_at, decoded_entries[i].key.end_at);
        try std.testing.expectEqualDeep(entry.value, decoded_entries[i].value);

        var decoded_copy = decoded_entries[i];
        try std.testing.expect(decoded_copy.is_valid());
    }
}

fn marshalUnmarshal(comptime T: type, alloc: std.mem.Allocator, value: T) !T {
    var s = stores.Mem.init(alloc);
    defer s.deinit();

    const m = try zigcelium.marshal(T, std.testing.io, s.wo(), value);
    return zigcelium.unmarshal(T, alloc, std.testing.io, s.ro(), m);
}

test "wire types marshal and unmarshal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const key_in = wantfs.WireKey{
        .backup = 4,
        .append = "alpha/beta",
        .end_at_delta = 12,
    };
    const key_out = try marshalUnmarshal(wantfs.WireKey, alloc, key_in);
    try std.testing.expectEqual(key_in.backup, key_out.backup);
    try std.testing.expectEqualStrings(key_in.append, key_out.append);
    try std.testing.expectEqual(key_in.end_at_delta, key_out.end_at_delta);

    const entry_in = wantfs.WireEntry{
        .key = .{
            .backup = 1,
            .append = "gamma",
            .end_at_delta = 7,
        },
        .value = .{ .extent = .{ .ref = .{ .cid = 0x1234 }, .len = 7 } },
    };
    const entry_out = try marshalUnmarshal(wantfs.WireEntry, alloc, entry_in);
    try std.testing.expectEqual(entry_in.key.backup, entry_out.key.backup);
    try std.testing.expectEqualStrings(entry_in.key.append, entry_out.key.append);
    try std.testing.expectEqual(entry_in.key.end_at_delta, entry_out.key.end_at_delta);
    try std.testing.expectEqualDeep(entry_in.value, entry_out.value);

    const index_in = wantfs.WireIndex{
        .entries = &.{
            .{
                .key = .{ .backup = 0, .append = "root/path", .end_at_delta = 99 },
                .value = .{ .info = .{ .mode = 0o100644 } },
            },
            .{
                .key = .{ .backup = 4, .append = "child", .end_at_delta = 0 },
                .value = .{ .info = .{ .mode = 0o040755 } },
            },
        },
        .first = .{
            .backup = 0,
            .append = "root/path",
            .end_at_delta = 99,
        },
        .last = .{
            .backup = 4,
            .append = "child",
            .end_at_delta = 0,
        },
        .item_count = 16,
        .byte_count = 512,
    };
    const index_out = try marshalUnmarshal(wantfs.WireIndex, alloc, index_in);
    try std.testing.expectEqualDeep(index_in.entries, index_out.entries);
    try std.testing.expectEqual(index_in.first.backup, index_out.first.backup);
    try std.testing.expectEqualStrings(index_in.first.append, index_out.first.append);
    try std.testing.expectEqual(index_in.first.end_at_delta, index_out.first.end_at_delta);
    try std.testing.expectEqual(index_in.last.backup, index_out.last.backup);
    try std.testing.expectEqualStrings(index_in.last.append, index_out.last.append);
    try std.testing.expectEqual(index_in.last.end_at_delta, index_out.last.end_at_delta);
    try std.testing.expectEqual(index_in.item_count, index_out.item_count);
    try std.testing.expectEqual(index_in.byte_count, index_out.byte_count);
}

test "symlinks roundtrip through importPath and materialize" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var src = std.testing.tmpDir(.{ .iterate = true });
    defer src.cleanup();
    try src.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "hello\n" });
    try src.dir.symLink(io, "a.txt", "link-to-a", .{});
    try src.dir.symLink(io, "/etc/hostname", "abs-link", .{});
    try src.dir.createDirPath(io, "sub");
    try src.dir.symLink(io, "../a.txt", "sub/rel-link", .{});

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    // importPath needs an absolute host path.
    var src_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const src_path_len = try src.dir.realPath(io, &src_path_buf);
    const seg = try wantfs.importPath(io, alloc, mem.wo(), src_path_buf[0..src_path_len]);

    var dst = std.testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    try wantfs.materialize(io, alloc, mem.ro(), seg, dst.dir);

    // materialize creates real symlinks on the host with the right targets.
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const t1 = try dst.dir.readLink(io, "link-to-a", &buf);
    try std.testing.expectEqualStrings("a.txt", buf[0..t1]);
    const t2 = try dst.dir.readLink(io, "abs-link", &buf);
    try std.testing.expectEqualStrings("/etc/hostname", buf[0..t2]);
    const t3 = try dst.dir.readLink(io, "sub/rel-link", &buf);
    try std.testing.expectEqualStrings("../a.txt", buf[0..t3]);

    // Re-import the materialized tree and confirm the symlink path, target,
    // and mode (0o120000) survive the round-trip.
    var dst_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dst_path_len = try dst.dir.realPath(io, &dst_path_buf);
    const seg2 = try wantfs.importPath(io, alloc, mem.wo(), dst_path_buf[0..dst_path_len]);

    var it = try wantfs.Iter.init(io, alloc, mem.ro(), seg2, .{});
    defer it.deinit();
    var info_seen = false;
    var extent_seen = false;
    while (try it.next(io)) |entry| {
        if (!std.mem.eql(u8, entry.key.path, "link-to-a")) continue;
        switch (entry.value) {
            .info => |info| {
                try std.testing.expectEqual(@as(u32, 0o120000), info.mode & 0o170000);
                info_seen = true;
            },
            .extent => |ext| {
                var ebuf: [64]u8 = undefined;
                const n = try mem.ro().get(io, ext.ref.cid, ebuf[0..ext.len]);
                try std.testing.expectEqualStrings("a.txt", ebuf[0..n]);
                extent_seen = true;
            },
        }
    }
    try std.testing.expect(info_seen);
    try std.testing.expect(extent_seen);
}

test "materialize creates parent directories for symlinks" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    // A segment may record a symlink without a directory entry for its parent
    // (an archive can omit directory headers); materialize must create the
    // parent on demand, as it already does for regular files.
    var w = wantfs.Writer.init(alloc, mem.wo());
    defer w.deinit();
    try w.putFile(io, "sub/link", 0o120000, "target");
    const seg = try w.flush(io);

    var dst = std.testing.tmpDir(.{ .iterate = true });
    defer dst.cleanup();
    try wantfs.materialize(io, alloc, mem.ro(), seg, dst.dir);

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try dst.dir.readLink(io, "sub/link", &buf);
    try std.testing.expectEqualStrings("target", buf[0..n]);
}

fn skipPrefixFilter(_: ?*anyopaque, path: []const u8, is_dir: bool) bool {
    _ = is_dir;
    return std.mem.startsWith(u8, path, "skip");
}

/// testEnv opens an LMDB environment for an importer cache in a "lmdb"
/// subdirectory of `dir`, creating it first.
fn testEnv(io: std.Io, dir: std.Io.Dir) !lmdb.Environment {
    try dir.createDirPath(io, "lmdb");
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = try std.Io.Dir.realPath(dir, io, &real_buf);
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/lmdb", .{real_buf[0..real_len]});
    path_buf[path.len] = 0;
    return lmdb.Environment.init(@ptrCast(path.ptr), .{ .max_dbs = 3 });
}

test "importer applies a filter during importEntries" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "keep" });
    try tmp.dir.writeFile(io, .{ .sub_path = "skip.tmp", .data = "skip" });
    try tmp.dir.createDirPath(io, "skip-dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "skip-dir/big.bin", .data = "big" });

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const env = try testEnv(io, tmp.dir);
    defer env.deinit();
    var cache = try wantfs.Importer.Cache.init(env);
    defer cache.deinit();
    var imp = try wantfs.Importer.init(io, &cache, mem.wo(), tmp.dir, .{ .func = skipPrefixFilter });

    const entries = try imp.importEntries(io, alloc, "");
    defer wantfs.freeEntries(alloc, entries);

    var saw_keep = false;
    for (entries) |e| {
        try std.testing.expect(!std.mem.startsWith(u8, e.key.path, "skip"));
        if (std.mem.eql(u8, e.key.path, "keep.txt")) saw_keep = true;
    }
    try std.testing.expect(saw_keep);
}

test "import cache round-trips extents and rejects stale entries" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const env = try testEnv(io, tmp.dir);
    defer env.deinit();
    var cache = try wantfs.Importer.Cache.init(env);
    defer cache.deinit();

    const exts = [_]wantfs.Extent{
        .{ .ref = .{ .cid = 0x1234 }, .len = 7 },
        .{ .ref = .{ .cid = 0x5678 }, .len = 9 },
    };
    try cache.put(io, "/abs/dir/file.txt", 16, 42, &exts);

    const got = (try cache.lookup(alloc, "/abs/dir/file.txt", 16, 42)).?;
    defer alloc.free(got);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqual(@as(u256, 0x1234), got[0].ref.cid);
    try std.testing.expectEqual(@as(u32, 7), got[0].len);
    try std.testing.expectEqual(@as(u256, 0x5678), got[1].ref.cid);
    try std.testing.expectEqual(@as(u32, 9), got[1].len);

    // A changed size or mtime, or an unknown key, is a miss.
    try std.testing.expect((try cache.lookup(alloc, "/abs/dir/file.txt", 17, 42)) == null);
    try std.testing.expect((try cache.lookup(alloc, "/abs/dir/file.txt", 16, 43)) == null);
    try std.testing.expect((try cache.lookup(alloc, "/abs/dir/other.txt", 16, 42)) == null);
}

test "import cache persists entries across environments" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const exts = [_]wantfs.Extent{
        .{ .ref = .{ .cid = 0xabad1dea }, .len = 128 },
    };

    {
        const env = try testEnv(io, tmp.dir);
        defer env.deinit();
        var cache = try wantfs.Importer.Cache.init(env);
        defer cache.deinit();
        try cache.put(io, "/abs/dir/persisted.bin", 128, 7, &exts);
    }

    {
        const env = try testEnv(io, tmp.dir);
        defer env.deinit();
        var cache = try wantfs.Importer.Cache.init(env);
        defer cache.deinit();
        const got = (try cache.lookup(alloc, "/abs/dir/persisted.bin", 128, 7)).?;
        defer alloc.free(got);
        try std.testing.expectEqual(@as(usize, 1), got.len);
        try std.testing.expectEqual(@as(u256, 0xabad1dea), got[0].ref.cid);
        try std.testing.expectEqual(@as(u32, 128), got[0].len);
    }
}

/// runProcess runs `argv` with `dir` as the working directory and fails the
/// test if the process exits non-zero.
fn runProcess(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, argv: []const []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.realPath(dir, io, &buf);
    const res = try std.process.run(alloc, io, .{ .argv = argv, .cwd = .{ .path = buf[0..len] } });
    defer {
        alloc.free(res.stdout);
        alloc.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("command failed ({s}):\n{s}\n", .{ argv[0], res.stderr });
        return error.CommandFailed;
    }
}

/// wantignoreOnly is the git-import filter the filter test below passes: it
/// skips the root `.wantignore` file, whatever the tree.
fn wantignoreOnly(_: ?*anyopaque, path: []const u8, _: bool) bool {
    return std.mem.eql(u8, path, ".wantignore");
}

test "GitImporter imports a commit's tree as a root" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try runProcess(alloc, io, tmp.dir, &.{ "git", "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hello from git\n" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/nested.txt", .data = "nested\n" });
    try runProcess(alloc, io, tmp.dir, &.{ "git", "add", "." });
    try runProcess(alloc, io, tmp.dir, &.{
        "git",            "-c",     "user.email=test@example.com", "-c",
        "user.name=Test", "commit", "-q",                          "-m",
        "init",
    });

    const repo = try git.Repo.open(tmp.dir, io);
    const head = try repo.resolve(io, alloc, "HEAD");

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();
    const imp = wantfs.GitImporter.init(repo, null, mem.rw().wo(), null);
    const root = try imp.importCommit(io, alloc, head);

    // The imported root must be readable back through the same store.
    const seg = try root.segment(io, mem.rw().wo());
    const hello = try wantfs.readFileAlloc(io, alloc, mem.rw().ro(), seg, "hello.txt");
    defer alloc.free(hello);
    try std.testing.expectEqualStrings("hello from git\n", hello);

    const nested = try wantfs.readFileAlloc(io, alloc, mem.rw().ro(), seg, "sub/nested.txt");
    defer alloc.free(nested);
    try std.testing.expectEqualStrings("nested\n", nested);
}

test "GitImporter skips submodule entries" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try runProcess(alloc, io, tmp.dir, &.{ "git", "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "kept.txt", .data = "kept\n" });
    try runProcess(alloc, io, tmp.dir, &.{ "git", "add", "." });
    try runProcess(alloc, io, tmp.dir, &.{
        "git",            "-c",     "user.email=test@example.com", "-c",
        "user.name=Test", "commit", "-q",                          "-m",
        "init",
    });

    // Record a gitlink (a submodule entry) in the index. The commit id is
    // well-formed but need not exist: a gitlink names another repository, and
    // nothing about it is stored in this tree.
    try runProcess(alloc, io, tmp.dir, &.{
        "git",                                                             "update-index", "--add", "--cacheinfo",
        "160000,0123456789012345678901234567890123456789,vendor/minijail",
    });
    try runProcess(alloc, io, tmp.dir, &.{
        "git",            "-c",     "user.email=test@example.com", "-c",
        "user.name=Test", "commit", "-q",                          "-m",
        "submodule",
    });

    const repo = try git.Repo.open(tmp.dir, io);
    const head = try repo.resolve(io, alloc, "HEAD");

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();
    const imp = wantfs.GitImporter.init(repo, null, mem.rw().wo(), null);
    const root = try imp.importCommit(io, alloc, head);
    const seg = try root.segment(io, mem.rw().wo());

    // The tree's own files import...
    const kept = try wantfs.readFileAlloc(io, alloc, mem.rw().ro(), seg, "kept.txt");
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("kept\n", kept);

    // ...and the gitlink leaves no entry behind: the vendor/ directory that
    // held it is recorded, but nothing at or under vendor/minijail is.
    var it = try wantfs.Iter.init(io, alloc, mem.rw().ro(), seg, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.key.path, "vendor/minijail")) {
            std.debug.print("unexpected entry: {s}\n", .{entry.key.path});
            return error.UnexpectedEntry;
        }
    }
}

test "GitImporter filter excludes a root path" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try runProcess(alloc, io, tmp.dir, &.{ "git", "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".wantignore", .data = "*.log\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "kept.txt", .data = "kept\n" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/.wantignore", .data = "nested\n" });
    try runProcess(alloc, io, tmp.dir, &.{ "git", "add", "." });
    try runProcess(alloc, io, tmp.dir, &.{
        "git",            "-c",     "user.email=test@example.com", "-c",
        "user.name=Test", "commit", "-q",                          "-m",
        "init",
    });

    const repo = try git.Repo.open(tmp.dir, io);
    const head = try repo.resolve(io, alloc, "HEAD");

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const imp = wantfs.GitImporter.init(repo, null, mem.rw().wo(), .{ .ctx = null, .func = wantignoreOnly });
    const root = try imp.importCommit(io, alloc, head);
    const seg = try root.segment(io, mem.rw().wo());

    // The filtered root file is gone; a nested one (not the root) stays.
    const kept = try wantfs.readFileAlloc(io, alloc, mem.rw().ro(), seg, "kept.txt");
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("kept\n", kept);

    const nested = try wantfs.readFileAlloc(io, alloc, mem.rw().ro(), seg, "sub/.wantignore");
    defer alloc.free(nested);
    try std.testing.expectEqualStrings("nested\n", nested);

    var it = try wantfs.Iter.init(io, alloc, mem.rw().ro(), seg, .{});
    defer it.deinit();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.key.path, ".wantignore")) {
            std.debug.print("unexpected entry: {s}\n", .{entry.key.path});
            return error.UnexpectedEntry;
        }
    }
}

test "GitImporter reads packed objects through the git fallback" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try runProcess(alloc, io, tmp.dir, &.{ "git", "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "packed.txt", .data = "packed away\n" });
    try runProcess(alloc, io, tmp.dir, &.{ "git", "add", "." });
    try runProcess(alloc, io, tmp.dir, &.{
        "git",            "-c",     "user.email=test@example.com", "-c",
        "user.name=Test", "commit", "-q",                          "-m",
        "init",
    });
    // Move every object into a pack (and drop the loose copies) so the loose
    // lookup misses and the `git cat-file` fallback is exercised.
    try runProcess(alloc, io, tmp.dir, &.{ "git", "repack", "-a", "-d" });
    try runProcess(alloc, io, tmp.dir, &.{ "git", "prune-packed" });

    const repo = try git.Repo.open(tmp.dir, io);
    const head = try repo.resolve(io, alloc, "HEAD");

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();
    const imp = wantfs.GitImporter.init(repo, null, mem.rw().wo(), null);
    const root = try imp.importCommit(io, alloc, head);

    const seg = try root.segment(io, mem.rw().wo());
    const data = try wantfs.readFileAlloc(io, alloc, mem.rw().ro(), seg, "packed.txt");
    defer alloc.free(data);
    try std.testing.expectEqualStrings("packed away\n", data);
}

test "GitImporter imports from a linked worktree" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try runProcess(alloc, io, tmp.dir, &.{ "git", "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hello from a worktree\n" });
    try runProcess(alloc, io, tmp.dir, &.{ "git", "add", "." });
    try runProcess(alloc, io, tmp.dir, &.{
        "git",            "-c",     "user.email=test@example.com", "-c",
        "user.name=Test", "commit", "-q",                          "-m",
        "init",
    });
    // A linked worktree's `.git` is a file pointing at the main repository's
    // gitdir; loose-object reads must fall back to `git cat-file` instead of
    // failing to open `.git/objects/...`.
    try runProcess(alloc, io, tmp.dir, &.{ "git", "worktree", "add", "-q", "wt", "HEAD" });

    const wt = try tmp.dir.openDir(io, "wt", .{ .iterate = true });
    defer wt.close(io);

    const repo = try git.Repo.open(wt, io);
    const head = try repo.resolve(io, alloc, "HEAD");

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();
    const imp = wantfs.GitImporter.init(repo, null, mem.rw().wo(), null);
    const root = try imp.importCommit(io, alloc, head);

    const seg = try root.segment(io, mem.rw().wo());
    const data = try wantfs.readFileAlloc(io, alloc, mem.rw().ro(), seg, "hello.txt");
    defer alloc.free(data);
    try std.testing.expectEqualStrings("hello from a worktree\n", data);
}

test "GitImporter caches blob extents by object ID" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try runProcess(alloc, io, tmp.dir, &.{ "git", "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hello from git\n" });
    try runProcess(alloc, io, tmp.dir, &.{ "git", "add", "." });
    try runProcess(alloc, io, tmp.dir, &.{
        "git",            "-c",     "user.email=test@example.com", "-c",
        "user.name=Test", "commit", "-q",                          "-m",
        "init",
    });

    const repo = try git.Repo.open(tmp.dir, io);
    const head = try repo.resolve(io, alloc, "HEAD");

    // The blob ID of hello.txt, read straight from the commit's tree.
    const commit_obj = try repo.getObject(io, alloc, head);
    const tree_id = switch (commit_obj) {
        .commit => |c| c.tree,
        else => unreachable,
    };
    const tree = switch (try repo.getObject(io, alloc, tree_id)) {
        .tree => |t| t,
        else => unreachable,
    };
    defer tree.deinit(alloc);
    var blob_id: ?git.ID = null;
    for (tree.entries) |e| {
        if (std.mem.eql(u8, e.name, "hello.txt")) blob_id = e.value;
    }
    const id = blob_id.?;

    const env = try testEnv(io, tmp.dir);
    defer env.deinit();
    var cache = try wantfs.GitImporter.Cache.init(env);
    defer cache.deinit();

    // A miss before the import.
    try std.testing.expect((try cache.lookup(alloc, id)) == null);

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();
    const imp = wantfs.GitImporter.init(repo, &cache, mem.rw().wo(), null);
    _ = try imp.importCommit(io, alloc, head);

    // The import populated the cache under the blob ID, with extents that read
    // back as the original contents.
    const exts = (try cache.lookup(alloc, id)).?;
    defer alloc.free(exts);
    try std.testing.expectEqual(@as(usize, 1), exts.len);
    const buf = try alloc.alloc(u8, exts[0].len);
    defer alloc.free(buf);
    const n = try mem.ro().get(io, exts[0].ref.cid, buf);
    try std.testing.expectEqualStrings("hello from git\n", buf[0..n]);
}

test "GitImporter tree cache round-trips entries" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const env = try testEnv(io, tmp.dir);
    defer env.deinit();
    var cache = try wantfs.GitImporter.Cache.init(env);
    defer cache.deinit();

    const names = [_][]const u8{ "a.txt", "sub", "z.bin" };
    const modes = [_]u32{ 0o100644, 0o040000, 0o100755 };
    const ids = [_]git.ID{
        .{ .sha1 = 0x0123456789abcdef0123456789abcdef01234567 },
        .{ .sha256 = 0x0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef },
        .{ .sha1 = 0 },
    };
    const entries = try alloc.alloc(git.Tree.Entry, names.len);
    for (entries, 0..) |*e, i| e.* = .{
        .name = try alloc.dupe(u8, names[i]),
        .mode = modes[i],
        .value = ids[i],
    };
    var tree = git.Tree{ .entries = entries };
    defer tree.deinit(alloc);

    const tree_id = git.ID{ .sha1 = 0xabcdef };
    try std.testing.expect((try cache.lookupTree(alloc, io, tree_id)) == null);
    try cache.putTree(io, tree_id, tree);

    const got = (try cache.lookupTree(alloc, io, tree_id)).?;
    defer got.deinit(alloc);
    try std.testing.expectEqual(entries.len, got.entries.len);
    for (got.entries, 0..) |e, i| {
        try std.testing.expectEqualStrings(names[i], e.name);
        try std.testing.expectEqual(modes[i], e.mode);
        try std.testing.expectEqual(ids[i], e.value);
    }
}

test "GitImporter reuses a cached root without walking the repository" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try runProcess(alloc, io, tmp.dir, &.{ "git", "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "cached root\n" });
    try runProcess(alloc, io, tmp.dir, &.{ "git", "add", "." });
    try runProcess(alloc, io, tmp.dir, &.{
        "git",            "-c",     "user.email=test@example.com", "-c",
        "user.name=Test", "commit", "-q",                          "-m",
        "init",
    });

    const repo = try git.Repo.open(tmp.dir, io);
    const head = try repo.resolve(io, alloc, "HEAD");

    const env = try testEnv(io, tmp.dir);
    defer env.deinit();
    var cache = try wantfs.GitImporter.Cache.init(env);
    defer cache.deinit();

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const first = try wantfs.GitImporter.init(repo, &cache, mem.rw().wo(), null).importCommit(io, alloc, head);
    const cached = (try cache.lookupRoot(io, head)).?;
    try std.testing.expectEqual(first.item_count, cached.item_count);
    try std.testing.expectEqual(first.byte_count, cached.byte_count);

    // Remove every object: a second import can only succeed through the root
    // cache, since the walk would have nothing to read.
    try tmp.dir.deleteTree(io, ".git/objects");

    const second = try wantfs.GitImporter.init(repo, &cache, mem.rw().wo(), null).importCommit(io, alloc, head);
    try std.testing.expectEqual(first.item_count, second.item_count);
    try std.testing.expectEqual(first.byte_count, second.byte_count);

    const seg = try second.segment(io, mem.rw().wo());
    const data = try wantfs.readFileAlloc(io, alloc, mem.rw().ro(), seg, "hello.txt");
    defer alloc.free(data);
    try std.testing.expectEqualStrings("cached root\n", data);
}

test "Segment and Root marshal as opaque refs and round-trip" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var w = wantfs.Writer.init(alloc, mem.wo());
    defer w.deinit();
    try w.putFile(io, "hello.txt", 0o100644, "hello opaque\n");
    const seg = try w.flush(io);

    // The wire form is the trivial stable Ref(Opaque), not the structural
    // annotated MIndex.
    comptime {
        if (zigcelium.typeOfMarshal(wantfs.Segment) != myc.Ref(myc.Opaque)) {
            @compileError("Segment must marshal to Ref(Opaque)");
        }
    }

    // Segment round-trips through an opaque ref and reads back.
    const ref = try seg.myceliumMarshal(io, mem.wo());
    const got = try wantfs.Segment.myceliumUnmarshal(io, alloc, mem.ro(), ref);
    const data = try wantfs.readFileAlloc(io, alloc, mem.ro(), got, "hello.txt");
    defer alloc.free(data);
    try std.testing.expectEqualStrings("hello opaque\n", data);

    // Root uses the same inner encoding and round-trips too.
    const root = wantfs.Root{
        .entries = seg.idx.entries,
        .item_count = seg.idx.item_count,
        .byte_count = seg.idx.byte_count,
    };
    const root_ref = try root.myceliumMarshal(io, mem.wo());
    const got_root = try wantfs.Root.myceliumUnmarshal(io, alloc, mem.ro(), root_ref);
    try std.testing.expectEqual(root.entries.len, got_root.entries.len);
    try std.testing.expectEqual(root.item_count, got_root.item_count);
    try std.testing.expectEqual(root.byte_count, got_root.byte_count);
}
