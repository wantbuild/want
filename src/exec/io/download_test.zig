const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myccanon = @import("myccanon");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");
const oci = @import("oci");
const oci_mock = oci.oci_mock;
const http_mock = @import("http_mock.zig");
const git = @import("git");
const dirhash = @import("dirhash");
const download = @import("download.zig");
const connect_timeout = @import("connect_timeout.zig");

// Set to `true` to run the download tests that fetch from remote servers
// (raw.githubusercontent.com / github.com). They are skipped by default so
// the suite runs offline and hermetic.
var remote_download_tests_enabled = false;

test "looksLikeSHA1 recognizes sha1-shaped CIDs" {
    // A sha1 digest in the leading 20 bytes with a zero tail looks like sha1.
    var sha1_bytes: [32]u8 = @splat(0);
    sha1_bytes[0] = 0xde;
    sha1_bytes[19] = 0xad;
    try std.testing.expect(download.looksLikeSHA1(@bitCast(sha1_bytes)));

    // A full 32-byte digest is a sha256 ID, not a sha1 one.
    const sha256_bytes: [32]u8 = @splat(0xab);
    try std.testing.expect(!download.looksLikeSHA1(@bitCast(sha256_bytes)));

    // The all-zero CID trivially has a zero tail.
    try std.testing.expect(download.looksLikeSHA1(@as(stores.CID, 0)));
}

test "zstdWindowLen sizes the window from the frame header" {
    // Not a zstd frame: the library default.
    const other = [_]u8{ 'n', 'o', 't', 'z', 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    var other_in: std.Io.Reader = .fixed(&other);
    try std.testing.expectEqual(std.compress.zstd.default_window_len, download.zstdWindowLen(&other_in));

    // A window descriptor: 128 MiB is exponent 17, mantissa 0.
    const big = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, (17 << 3) };
    var big_in: std.Io.Reader = .fixed(&big);
    try std.testing.expectEqual(@as(u32, 128 * 1024 * 1024), download.zstdWindowLen(&big_in));
    // The probe leaves the header in place for the decompressor.
    try std.testing.expectEqual(@as(u8, 0x28), try big_in.peekByte());

    // Exponent 0, mantissa 1: 1024 + 1024/8 bytes.
    const small = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, 0b001 };
    var small_in: std.Io.Reader = .fixed(&small);
    try std.testing.expectEqual(@as(u32, 1152), download.zstdWindowLen(&small_in));

    // Above the decoder cap: reported as the default so the frame fails
    // with WindowOversize instead of sizing a buffer for it.
    const too_big = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0x00, (18 << 3) };
    var too_big_in: std.Io.Reader = .fixed(&too_big);
    try std.testing.expectEqual(std.compress.zstd.default_window_len, download.zstdWindowLen(&too_big_in));

    // A single-segment frame's window is its content size (4 bytes here).
    const single = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0b10100000, 0x00, 0x10, 0x00, 0x00 };
    var single_in: std.Io.Reader = .fixed(&single);
    try std.testing.expectEqual(@as(u32, 4096), download.zstdWindowLen(&single_in));

    // A 2-byte content size encodes values 256..65791 (RFC 8878).
    const single2 = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0b01100000, 0x00, 0x01 };
    var single2_in: std.Io.Reader = .fixed(&single2);
    try std.testing.expectEqual(@as(u32, 512), download.zstdWindowLen(&single2_in));

    // Dictionary frames are rejected by the decompressor; no sizing.
    const dict = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0b00000001, 0x00 };
    var dict_in: std.Io.Reader = .fixed(&dict);
    try std.testing.expectEqual(std.compress.zstd.default_window_len, download.zstdWindowLen(&dict_in));

    // A truncated header cannot be sized.
    const truncated = [_]u8{ 0x28, 0xb5, 0x2f };
    var truncated_in: std.Io.Reader = .fixed(&truncated);
    try std.testing.expectEqual(std.compress.zstd.default_window_len, download.zstdWindowLen(&truncated_in));
}

test "git commit tree task round-trips" {
    const alloc = std.testing.allocator;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    const tree_task = download.GitCommitTreeTask{
        .url = "https://example.com/repo.git",
        .commit = @as(stores.CID, 0x1234),
    };

    const av = try exec_root.task_marshaller.makeAnyValue(download.GitCommitTreeTask, std.testing.io, store.wo(), tree_task);
    const got = try exec_root.task_marshaller.unwrapAnyValue(download.GitCommitTreeTask, std.testing.io, aalloc, store.ro(), av);
    try std.testing.expectEqualStrings("https://example.com/repo.git", got.url);
    try std.testing.expectEqual(@as(stores.CID, 0x1234), got.commit);
}

test "download.git_commit_tree imports a commit tree from a bare fetch" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // A source repository with one commit: a top-level file and a nested one.
    var src_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer src_tmp.cleanup();

    try runGit(alloc, io, src_tmp.dir, &.{ "init", "-q" });
    try src_tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hello from git\n" });
    try src_tmp.dir.createDirPath(io, "sub");
    try src_tmp.dir.writeFile(io, .{ .sub_path = "sub/nested.txt", .data = "nested\n" });
    try runGit(alloc, io, src_tmp.dir, &.{ "add", "." });
    try runGit(alloc, io, src_tmp.dir, &.{
        "-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", "init",
    });

    const src_repo = try git.Repo.open(std.testing.allocator, src_tmp.dir, io);
    const head = try src_repo.resolve(io, alloc, "HEAD");
    var hex_buf: [git.MAX_HEX_LEN]u8 = undefined;
    const head_hex = head.hex(&hex_buf);

    // The task carries a sha1 commit as the leading 20 digest bytes with a
    // zero tail; the executor recognizes the shape with looksLikeSHA1.
    const commit_cid = cidFromSha1Hex(head_hex);

    var url_buf: [std.fs.max_path_bytes]u8 = undefined;
    const url_len = try std.Io.Dir.realPath(src_tmp.dir, io, &url_buf);
    const url = url_buf[0..url_len];

    var state_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer state_tmp.cleanup();

    var system = try sys.System.initTest(state_tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const tree_task = download.GitCommitTreeTask{ .url = url, .commit = commit_cid };
    const op_list = try myccanon.SmallString.init("download.git_commit_tree");
    const input = try exec_root.task_marshaller.makeAnyValue(download.GitCommitTreeTask, io, rw.wo(), tree_task);
    const task = sys.Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    // The imported tree must carry the commit's files.
    const root = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, io, std.testing.allocator, rw.ro(), got);
    defer root.deinit(std.testing.allocator);
    const hello = try wantfs.readFileAlloc(io, alloc, rw.ro(), root, "hello.txt");
    defer alloc.free(hello);
    try std.testing.expectEqualStrings("hello from git\n", hello);
    const nested = try wantfs.readFileAlloc(io, alloc, rw.ro(), root, "sub/nested.txt");
    defer alloc.free(nested);
    try std.testing.expectEqualStrings("nested\n", nested);
}

test "oci image task round-trips" {
    const alloc = std.testing.allocator;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    const image_task = download.OCIImageTask{
        .url = "https://ghcr.io/v2/",
        .repo = "rblaine95/debian",
        .hash = @as(stores.CID, 42),
        .algo = "sha256",
    };

    const av = try exec_root.task_marshaller.makeAnyValue(download.OCIImageTask, std.testing.io, store.wo(), image_task);
    const got = try exec_root.task_marshaller.unwrapAnyValue(download.OCIImageTask, std.testing.io, aalloc, store.ro(), av);
    try std.testing.expectEqualStrings(image_task.url, got.url);
    try std.testing.expectEqualStrings(image_task.repo, got.repo);
    try std.testing.expectEqualStrings("sha256", got.algo);
    try std.testing.expectEqual(@as(stores.CID, 42), got.hash);
}

// checkedProcReturningSegment builds a Proc[CheckedInput, wantfs.MSegment]
// whose program ignores its input and returns `seg` as its embedded data. It
// is the hermetic stand-in for a spore callback: the VM's data node returns
// the prog's data AnyValue, so the callback's result is the wrapped Segment.
fn checkedProcReturningSegment(alloc: std.mem.Allocator, io: std.Io, wo: stores.WO, seg: wantfs.Segment) !myc.Proc(download.CheckedInput, wantfs.MSegment) {
    const data = try zmyc.makeAnyValue(wantfs.Segment, io, wo, seg);
    var builder = myc.Builder.init(alloc);
    defer builder.deinit();
    _ = try builder.data();
    builder.setData(data);
    const prog = try builder.flush(io, wo);
    return .{ .prog = prog };
}

// unitInputAnyValue returns a Unit AnyValue, the opaque task input for tests
// whose callback ignores it.
fn unitInputAnyValue(io: std.Io, wo: stores.WO) !myc.AnyValue {
    return zmyc.makeAnyValue(myc.Unit, io, wo, myc.Unit{ .data = .{} });
}

test "checked task round-trips" {
    const alloc = std.testing.allocator;
    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const io = std.testing.io;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var w = try wantfs.Writer.init(alloc, store.wo());
    defer w.deinit();
    try w.putFile(io, "hello.txt", 0o100644, "hi");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    const fs = try checkedProcReturningSegment(alloc, io, store.wo(), root);
    const input = try unitInputAnyValue(io, store.wo());
    const checked = download.CheckedTask{ .fs = fs, .input = input, .hash = @as(stores.CID, 12345) };

    const av = try exec_root.task_marshaller.makeAnyValue(download.CheckedTask, io, store.wo(), checked);
    const got = try exec_root.task_marshaller.unwrapAnyValue(download.CheckedTask, io, aalloc, store.ro(), av);
    try std.testing.expectEqual(@as(stores.CID, 12345), got.hash);
    try std.testing.expectEqual(fs.prog.ref.cid, got.fs.prog.ref.cid);
    try std.testing.expectEqual(input.ref.cid, got.input.ref.cid);
}

test "segmentDirhash matches a host-dir dirhash of the same tree" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // The same logical tree, once on the host filesystem and once in wantfs.
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "abc", .data = "data for abc" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/xyz", .data = "data for subdir xyz" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buf);
    const host = try dirhash.hashDir(dirhash.Blake3, alloc, io, path_buf[0..len], "");

    var store = stores.Mem.init(alloc);
    defer store.deinit();
    const rw = store.rw();
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.putFile(io, "abc", 0o100644, "data for abc");
    try w.startFile(io, "sub/", 0o040755);
    try w.putFile(io, "sub/xyz", 0o100644, "data for subdir xyz");
    const root = try (try w.flush(io)).clone(alloc);
    defer root.deinit(alloc);

    const from_seg = try download.segmentDirhash(io, alloc, rw.ro(), root);
    try std.testing.expectEqual(@as(stores.CID, @bitCast(host)), from_seg);
}

test "download.checked injects internet and verifies the callback FS" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.putFile(io, "hello.txt", 0o100644, "hi");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    // The expected hash is the dirhash/BLAKE3 fingerprint of the callback FS:
    // the same computation the op performs.
    const expected = try download.segmentDirhash(io, alloc, rw.ro(), root);
    const fs = try checkedProcReturningSegment(alloc, io, rw.wo(), root);
    const checked = download.CheckedTask{ .fs = fs, .input = try unitInputAnyValue(io, rw.wo()), .hash = expected };

    const op_list = try myccanon.SmallString.init("download.checked");
    const input = try exec_root.task_marshaller.makeAnyValue(download.CheckedTask, io, rw.wo(), checked);
    const task = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), task);
    const res = try spawned[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const got_root = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, io, std.testing.allocator, rw.ro(), got);
    defer got_root.deinit(std.testing.allocator);
    try std.testing.expectEqual(root.index.ref, got_root.index.ref);
}

test "download.checked reports the actual checksum on mismatch" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    try w.putFile(io, "hello.txt", 0o100644, "hi");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    const expected = try download.segmentDirhash(io, alloc, rw.ro(), root);
    const fs = try checkedProcReturningSegment(alloc, io, rw.wo(), root);
    // Deliberately wrong: flip a bit in the expected fingerprint.
    const checked = download.CheckedTask{ .fs = fs, .input = try unitInputAnyValue(io, rw.wo()), .hash = expected ^ 1 };

    const op_list = try myccanon.SmallString.init("download.checked");
    const input = try exec_root.task_marshaller.makeAnyValue(download.CheckedTask, io, rw.wo(), checked);
    const task = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), task);
    const res = try spawned[1].await();
    const err_val = switch (res) {
        .ok => return error.Unexpected,
        .err => |v| v,
    };

    // The err is a Failure whose message carries the actual checksum so the
    // caller can update the pin.
    const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
    const f = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, io, alloc, rw.ro(), err_val);
    defer alloc.free(f.code);
    defer alloc.free(f.message);
    defer alloc.free(f.trace);
    try std.testing.expectEqualStrings("HashMismatch", f.code);
    try std.testing.expect(std.mem.indexOf(u8, f.message, "checksum mismatch") != null);

    var actual_buf: [64]u8 = undefined;
    const actual_hex = oci.cidToHex(expected, &actual_buf);
    try std.testing.expect(std.mem.indexOf(u8, f.message, actual_hex) != null);
}

test "download.checked reports an empty callback FS, not a checksum mismatch" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    // An empty output is what a failed fetch leaves behind. The pin is not the
    // empty hash, so the op must report that the download did not complete
    // instead of telling the caller to pin the empty-tree checksum.
    var w = try wantfs.Writer.init(alloc, rw.wo());
    defer w.deinit();
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    const fs = try checkedProcReturningSegment(alloc, io, rw.wo(), root);
    const checked = download.CheckedTask{ .fs = fs, .input = try unitInputAnyValue(io, rw.wo()), .hash = @as(stores.CID, 12345) };

    const op_list = try myccanon.SmallString.init("download.checked");
    const input = try exec_root.task_marshaller.makeAnyValue(download.CheckedTask, io, rw.wo(), checked);
    const task = sys.Task{ .op_name = op_list, .input = input };

    const spawned = try system.spawn(rw.ro(), task);
    const res = try spawned[1].await();
    const err_val = switch (res) {
        .ok => return error.Unexpected,
        .err => |v| v,
    };

    const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
    const f = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, io, alloc, rw.ro(), err_val);
    defer alloc.free(f.code);
    defer alloc.free(f.message);
    defer alloc.free(f.trace);
    try std.testing.expectEqualStrings("EmptyDownload", f.code);
    try std.testing.expect(std.mem.indexOf(u8, f.message, "empty") != null);
}

test "system spawns download.oci_image root job" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // Point at the RFC 863 discard port on loopback: nothing listens there so
    // the connect fails without needing outbound network access. The task is
    // given a zero image id so it could never match even if the connect had
    // succeeded.
    const image_task = download.OCIImageTask{
        .url = "http://127.0.0.1:9/v2/",
        .repo = "library/empty",
        .hash = @as(stores.CID, 0),
        .algo = "sha256",
    };

    const op_list = try myccanon.SmallString.init("download.oci_image");
    const input = try exec_root.task_marshaller.makeAnyValue(download.OCIImageTask, std.testing.io, wo, image_task);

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

test "tree task round-trips" {
    const alloc = std.testing.allocator;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var urls = [_][]const u8{"https://example.com/foo.tar"};
    const tree_task = download.TreeTask{
        .urls = urls[0..],
        .hash = @as(stores.CID, 0),
        .algo = .BLAKE3,
        .format = .TAR,
        .compression = .XZ,
    };

    const av = try exec_root.task_marshaller.makeAnyValue(download.TreeTask, std.testing.io, store.wo(), tree_task);
    const got = try exec_root.task_marshaller.unwrapAnyValue(download.TreeTask, std.testing.io, aalloc, store.ro(), av);
    try std.testing.expectEqual(download.ArchiveFormat.TAR, got.format);
    try std.testing.expectEqual(download.CompressionFormat.XZ, got.compression);
}

test "system spawns download.file root job" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // Point at the RFC 863 discard port on loopback: nothing listens there so
    // the connect fails without needing outbound network access. The task is
    // issued a zero hash so it can never match even if the connect somehow
    // succeeded.
    var urls = [_][]const u8{"http://127.0.0.1:9/"};
    const file_task = download.FileTask{
        .urls = urls[0..],
        .hash = @as(stores.CID, 0),
        .algo = .BLAKE3,
    };

    const op_list = try myccanon.SmallString.init("download.file");
    const input = try exec_root.task_marshaller.makeAnyValue(download.FileTask, std.testing.io, wo, file_task);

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

// TestContent is one generated payload plus the keyed-BLAKE3 CID the download
// executor uses to verify it.
const TestContent = struct {
    data: []u8,
    cid: stores.CID,
};

// testContent fills a buffer with a deterministic pattern and returns it with
// its keyed-BLAKE3 (zero key) content address.
fn testContent(alloc: std.mem.Allocator, len: usize) !TestContent {
    const data = try alloc.alloc(u8, len);
    errdefer alloc.free(data);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(data, &digest, .{ .key = @as([32]u8, @splat(0)) });
    return .{ .data = data, .cid = @bitCast(digest) };
}

// downloadFileBytes runs a download.file task for `urls` (which must serve
// the content addressed by `expected`) through the system and returns the
// downloaded bytes.
fn downloadFileBytes(
    alloc: std.mem.Allocator,
    urls: [][]const u8,
    expected: stores.CID,
    algo: download.HashAlgo,
    compression: download.CompressionFormat,
) ![]u8 {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const file_task = download.FileTask{
        .urls = urls,
        .hash = expected,
        .algo = algo,
        .compression = compression,
    };

    const op_list = try myccanon.SmallString.init("download.file");
    const input = try exec_root.task_marshaller.makeAnyValue(download.FileTask, std.testing.io, wo, file_task);
    const task = sys.Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.DownloadFailed,
    };

    const root = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, rw.ro(), got);
    defer root.deinit(std.testing.allocator);
    return wantfs.readFileAlloc(std.testing.io, alloc, rw.ro(), root, "");
}

// mockUrls returns "<base>/a" and "<base>/b" for a started mock server; every
// path serves the same content.
fn mockUrls(alloc: std.mem.Allocator, base: []const u8) ![2][]const u8 {
    return .{
        try std.fmt.allocPrint(alloc, "{s}/a", .{base}),
        try std.fmt.allocPrint(alloc, "{s}/b", .{base}),
    };
}

test "download.file stitches chunked downloads from multiple URLs" {
    // More than two chunks with the 1 MiB chunk size, so several ranges are
    // fetched and stitched back together in order.
    const content = try testContent(std.testing.allocator, 3 * (1 << 20) + 123);
    defer std.testing.allocator.free(content.data);

    var server = try http_mock.MockServer.init(std.testing.allocator, std.testing.io, "127.0.0.1", content.data);
    defer server.deinit();
    try server.start();

    var urls = try mockUrls(std.testing.allocator, server.base_host);
    defer {
        std.testing.allocator.free(urls[0]);
        std.testing.allocator.free(urls[1]);
    }

    const got = try downloadFileBytes(std.testing.allocator, urls[0..], content.cid, .BLAKE3, .NONE);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(u8, content.data, got);

    // The parallel path ran: at least one HEAD probe (the probes race) and
    // exactly one range request per chunk, with no full-body GET fallback.
    try std.testing.expect(server.head_count.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(usize, 4), server.range_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), server.full_count.load(.acquire));
}

test "download.file verifies a sha1 content address" {
    const content = try testContent(std.testing.allocator, 4096);
    defer std.testing.allocator.free(content.data);

    var server = try http_mock.MockServer.init(std.testing.allocator, std.testing.io, "127.0.0.1", content.data);
    defer server.deinit();
    try server.start();

    var urls = try mockUrls(std.testing.allocator, server.base_host);
    defer {
        std.testing.allocator.free(urls[0]);
        std.testing.allocator.free(urls[1]);
    }

    const expected = sha1Cid(content.data);

    // One URL takes the full-body GET path, two the parallel chunked path;
    // both compare the padded 20-byte digest.
    const got_one = try downloadFileBytes(std.testing.allocator, urls[0..1], expected, .SHA1, .NONE);
    defer std.testing.allocator.free(got_one);
    try std.testing.expectEqualSlices(u8, content.data, got_one);

    const got = try downloadFileBytes(std.testing.allocator, urls[0..], expected, .SHA1, .NONE);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(u8, content.data, got);
}

test "download.file falls back to a full GET when HEAD is rejected" {
    const content = try testContent(std.testing.allocator, 2 * (1 << 20) + 17);
    defer std.testing.allocator.free(content.data);

    var server = try http_mock.MockServer.init(std.testing.allocator, std.testing.io, "127.0.0.1", content.data);
    server.reject_head = true;
    defer server.deinit();
    try server.start();

    var urls = try mockUrls(std.testing.allocator, server.base_host);
    defer {
        std.testing.allocator.free(urls[0]);
        std.testing.allocator.free(urls[1]);
    }

    const got = try downloadFileBytes(std.testing.allocator, urls[0..], content.cid, .BLAKE3, .NONE);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(u8, content.data, got);

    // The size probe found no usable HEAD, so nothing was fetched by range.
    try std.testing.expect(server.head_count.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(usize, 0), server.range_count.load(.acquire));
    try std.testing.expect(server.full_count.load(.acquire) >= 1);
}

test "download.file falls back to a full GET when the server ignores ranges" {
    const content = try testContent(std.testing.allocator, 2 * (1 << 20) + 17);
    defer std.testing.allocator.free(content.data);

    var server = try http_mock.MockServer.init(std.testing.allocator, std.testing.io, "127.0.0.1", content.data);
    server.ignore_range = true;
    defer server.deinit();
    try server.start();

    var urls = try mockUrls(std.testing.allocator, server.base_host);
    defer {
        std.testing.allocator.free(urls[0]);
        std.testing.allocator.free(urls[1]);
    }

    const got = try downloadFileBytes(std.testing.allocator, urls[0..], content.cid, .BLAKE3, .NONE);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(u8, content.data, got);

    // The HEAD probe worked, but every range request was answered with a full
    // 200, so the parallel attempt was abandoned for the GET fallback.
    try std.testing.expect(server.head_count.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(usize, 0), server.range_count.load(.acquire));
    try std.testing.expect(server.full_count.load(.acquire) >= 2);
}

test "download.file proceeds past an unreachable URL" {
    const content = try testContent(std.testing.allocator, 2 * (1 << 20) + 5);
    defer std.testing.allocator.free(content.data);

    var server = try http_mock.MockServer.init(std.testing.allocator, std.testing.io, "127.0.0.1", content.data);
    defer server.deinit();
    try server.start();

    const url = try std.fmt.allocPrint(std.testing.allocator, "{s}/a", .{server.base_host});
    defer std.testing.allocator.free(url);

    // The discard port has no listener, so the chunks assigned to it fail;
    // it is then dropped and every chunk is served by range from the live
    // URL, with no fallback to a full-body GET.
    var urls = [_][]const u8{ "http://127.0.0.1:9/", url };
    const got = try downloadFileBytes(std.testing.allocator, urls[0..], content.cid, .BLAKE3, .NONE);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(u8, content.data, got);
    try std.testing.expect(server.range_count.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(usize, 0), server.full_count.load(.acquire));
}

test "connect timeout passes a live connect through" {
    const io = std.testing.io;

    var addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .kernel_backlog = 8, .reuse_address = true });
    defer server.deinit(io);

    var connect_io = connect_timeout.wrap(io);
    const sock = try server.socket.address.connect(connect_io.io(), .{ .mode = .stream });
    var client_side = sock;
    defer client_side.close(io);

    const accepted = try server.accept(io);
    var server_side = accepted;
    defer server_side.close(io);
}

test "connect timeout abandons a connect that never completes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;

    var blackhole = try http_mock.Blackhole.init(std.testing.allocator, io, "127.0.0.1");
    defer blackhole.deinit();

    // Shorten the 5-second default so the blackhole connect is cheap.
    const old_deadline = connect_timeout.connect_deadline;
    connect_timeout.connect_deadline = .fromMilliseconds(100);
    defer connect_timeout.connect_deadline = old_deadline;

    var connect_io = connect_timeout.wrap(io);
    const start = std.Io.Timestamp.now(io, .awake);
    const got = blackhole.address.connect(connect_io.io(), .{ .mode = .stream });
    const elapsed = start.untilNow(io, .awake);

    try std.testing.expectError(error.Timeout, got);
    try std.testing.expect(elapsed.nanoseconds >= 100 * std.time.ns_per_ms);
    try std.testing.expect(elapsed.nanoseconds < 5 * std.time.ns_per_s);
}

test "download.file skips a mirror whose connect times out" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    // More than one chunk, so the bad mirror is assigned at least one range
    // request in every URL order.
    const content = try testContent(std.testing.allocator, 2 * (1 << 20) + 17);
    defer std.testing.allocator.free(content.data);

    var server = try http_mock.MockServer.init(std.testing.allocator, std.testing.io, "127.0.0.1", content.data);
    defer server.deinit();
    try server.start();

    var blackhole = try http_mock.Blackhole.init(std.testing.allocator, std.testing.io, "127.0.0.1");
    defer blackhole.deinit();

    const good = try std.fmt.allocPrint(std.testing.allocator, "{s}/a", .{server.base_host});
    defer std.testing.allocator.free(good);

    const old_deadline = connect_timeout.connect_deadline;
    connect_timeout.connect_deadline = .fromMilliseconds(100);
    defer connect_timeout.connect_deadline = old_deadline;

    // The blackhole answers neither a HEAD nor a range: its connects time
    // out, the URL is dropped from the attempt, and the live mirror serves
    // every chunk. No full-body GET fallback is needed.
    var urls = [_][]const u8{ blackhole.base_host, good };
    const got = try downloadFileBytes(std.testing.allocator, urls[0..], content.cid, .BLAKE3, .NONE);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(u8, content.data, got);

    try std.testing.expect(server.head_count.load(.acquire) >= 1);
    try std.testing.expect(server.range_count.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(usize, 0), server.full_count.load(.acquire));
}

test "download.file times out a sole mirror that never connects" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var blackhole = try http_mock.Blackhole.init(std.testing.allocator, std.testing.io, "127.0.0.1");
    defer blackhole.deinit();

    const old_deadline = connect_timeout.connect_deadline;
    connect_timeout.connect_deadline = .fromMilliseconds(100);
    defer connect_timeout.connect_deadline = old_deadline;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // A zero hash can never match; the point is the connect, which must be
    // abandoned with error.Timeout before any bytes are read.
    var urls = [_][]const u8{blackhole.base_host};
    const file_task = download.FileTask{
        .urls = urls[0..],
        .hash = @as(stores.CID, 0),
        .algo = .BLAKE3,
    };

    const op_list = try myccanon.SmallString.init("download.file");
    const input = try exec_root.task_marshaller.makeAnyValue(download.FileTask, std.testing.io, wo, file_task);
    const task = sys.Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const start = std.Io.Timestamp.now(std.testing.io, .awake);
    const got = result[1].await();
    const elapsed = start.untilNow(std.testing.io, .awake);

    try std.testing.expectError(error.Timeout, got);
    try std.testing.expect(elapsed.nanoseconds >= 100 * std.time.ns_per_ms);
    try std.testing.expect(elapsed.nanoseconds < 5 * std.time.ns_per_s);
}

// gzipPayload is `gzip -n -9` of gzipPayloadPlain, so the mock server can
// serve a payload the task declares with `compression = .GZIP`.
const gzipPayloadPlain = "download.file decompressed payload\n";
const gzipPayload = [_]u8{
    0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x03, 0x4b, 0xc9, 0x2f, 0xcf, 0xcb, 0xc9, 0x4f, 0x4c, 0xd1, 0x4b, 0xcb, 0xcc, 0x49, 0x55, 0x48, 0x49, 0x4d, 0xce, 0xcf, 0x2d, 0x28, 0x4a, 0x2d, 0x2e, 0x4e, 0x4d, 0x51, 0x28, 0x48, 0xac, 0x04, 0xc9, 0x70, 0x01, 0x00, 0x04, 0x86, 0x74, 0x6e, 0x23, 0x00, 0x00, 0x00,
};

test "download.file decompresses an explicitly compressed payload" {
    // The hash covers the payload as downloaded (the compressed bytes); the
    // returned file holds the decompressed bytes.
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(&gzipPayload, &digest, .{ .key = @as([32]u8, @splat(0)) });
    const expected: stores.CID = @bitCast(digest);

    var server = try http_mock.MockServer.init(std.testing.allocator, std.testing.io, "127.0.0.1", &gzipPayload);
    defer server.deinit();
    try server.start();

    var urls = try mockUrls(std.testing.allocator, server.base_host);
    defer {
        std.testing.allocator.free(urls[0]);
        std.testing.allocator.free(urls[1]);
    }

    // Two URLs, but a compressed payload takes the full-body GET path: the
    // parallel chunk sink cannot feed the streaming decompressor.
    const got = try downloadFileBytes(std.testing.allocator, urls[0..], expected, .BLAKE3, .GZIP);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(gzipPayloadPlain, got);
    try std.testing.expectEqual(@as(usize, 0), server.range_count.load(.acquire));
    try std.testing.expect(server.full_count.load(.acquire) >= 1);

    // One URL also takes the whole-body GET fallback path.
    const got_one = try downloadFileBytes(std.testing.allocator, urls[0..1], expected, .BLAKE3, .GZIP);
    defer std.testing.allocator.free(got_one);
    try std.testing.expectEqualStrings(gzipPayloadPlain, got_one);
    try std.testing.expect(server.full_count.load(.acquire) >= 2);
}

test "download.tree stitches chunks from multiple URLs" {
    // The xz tar fixture is smaller than one chunk, so the parallel tree path
    // runs a single range request; the point is that execTree routes the
    // multi-URL download through the chunked path and expands the stitched
    // archive.
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(&xzTar, &digest, .{ .key = @as([32]u8, @splat(0)) });
    const expected: stores.CID = @bitCast(digest);

    var server = try http_mock.MockServer.init(std.testing.allocator, std.testing.io, "127.0.0.1", &xzTar);
    defer server.deinit();
    try server.start();

    var urls = try mockUrls(std.testing.allocator, server.base_host);
    defer {
        std.testing.allocator.free(urls[0]);
        std.testing.allocator.free(urls[1]);
    }

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const tree_task = download.TreeTask{
        .urls = urls[0..],
        .hash = expected,
        .algo = .BLAKE3,
        .format = .TAR,
        .compression = .XZ,
    };

    const op_list = try myccanon.SmallString.init("download.tree");
    const input = try exec_root.task_marshaller.makeAnyValue(download.TreeTask, std.testing.io, wo, tree_task);
    const task = sys.Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.DownloadFailed,
    };

    const root = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, rw.ro(), got);
    defer root.deinit(std.testing.allocator);
    try std.testing.expect(root.index.cumm_count >= 4);

    // The parallel path ran: at least one HEAD probe (the probes race) and a
    // range GET, with no full-body GET.
    try std.testing.expect(server.head_count.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(usize, 1), server.range_count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), server.full_count.load(.acquire));
}

// arArchiveWithMember builds a minimal ar(5) archive holding one member named
// `name`, the container shape a .deb uses. After the "!<arch>\n" magic the
// header is 60 bytes: name (16), mtime (12), uid (6), gid (6), mode (8), size
// in decimal (10), then "`\n"; member data is padded to an even offset.
fn arArchiveWithMember(alloc: std.mem.Allocator, name: []const u8, data: []const u8) ![]u8 {
    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();

    try out.appendSlice("!<arch>\n");
    var header: [60]u8 = @splat(' ');
    @memcpy(header[0..name.len], name);
    _ = try std.fmt.bufPrint(header[48..58], "{d}", .{data.len});
    @memcpy(header[58..60], "`\n");

    try out.appendSlice(&header);
    try out.appendSlice(data);
    if (data.len % 2 == 1) try out.append('\n');
    return out.toOwnedSlice();
}

test "download.tree expands a deb with an explicitly compressed data member" {
    // A minimal .deb: an ar archive whose data.tar.xz member is the xz tar
    // fixture. The declared compression applies to the member, not the ar
    // container.
    const deb = try arArchiveWithMember(std.testing.allocator, "data.tar.xz", &xzTar);
    defer std.testing.allocator.free(deb);

    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(deb, &digest, .{ .key = @as([32]u8, @splat(0)) });
    const expected: stores.CID = @bitCast(digest);

    var server = try http_mock.MockServer.init(std.testing.allocator, std.testing.io, "127.0.0.1", deb);
    defer server.deinit();
    try server.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    const url = try std.fmt.allocPrint(std.testing.allocator, "{s}/test.deb", .{server.base_host});
    defer std.testing.allocator.free(url);
    var urls = [_][]const u8{url};

    const tree_task = download.TreeTask{
        .urls = urls[0..],
        .hash = expected,
        .algo = .BLAKE3,
        .format = .DEB,
        .compression = .XZ,
    };

    const op_list = try myccanon.SmallString.init("download.tree");
    const input = try exec_root.task_marshaller.makeAnyValue(download.TreeTask, std.testing.io, wo, tree_task);
    const task = sys.Task{ .op_name = op_list, .input = input };

    const result = try system.spawn(rw.ro(), task);
    const res = try result[1].await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.DownloadFailed,
    };

    const root = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, rw.ro(), got);
    defer root.deinit(std.testing.allocator);
    try std.testing.expect(root.index.cumm_count >= 4);
}

test "download.file fetches go.mod from the pinned blobcache commit" {
    // SKIP: fetches from a remote server. Set `remote_download_tests_enabled`
    // to `true` at the top of this file to re-enable.
    if (!remote_download_tests_enabled) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // Content-addressed download of the go.mod pinned at the commit below.
    // The expected hash is keyed BLAKE3 (zero key) of the raw file bytes at
    // that commit, matching the executor's blake3 scheme, so the download only
    // succeeds if the served bytes match exactly.
    const url = "https://raw.githubusercontent.com/blobcache/blobcache/fb7b9b698a178476b07d573d3083452d7e24a58d/go.mod";
    const expected_cid = cidFromHex("400d7219cd0f05cd5cac2a0d853c21bdfe850b3688f4d8f592800858d23278a0");

    var urls = [_][]const u8{url};
    const file_task = download.FileTask{
        .urls = urls[0..],
        .hash = expected_cid,
        .algo = .BLAKE3,
    };

    const op_list = try myccanon.SmallString.init("download.file");
    const input = try exec_root.task_marshaller.makeAnyValue(download.FileTask, std.testing.io, wo, file_task);

    const task = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];

    const res = job.await() catch |err| {
        std.debug.print("download job failed: {s}\n", .{@errorName(err)});
        return err;
    };
    const got = switch (res) {
        .ok => |v| v.value,
        .err => return error.Unexpected,
    };

    const root = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, rw.ro(), got);
    defer root.deinit(std.testing.allocator);
    const content = try wantfs.readFileAlloc(std.testing.io, std.testing.allocator, rw.ro(), root, "");
    defer std.testing.allocator.free(content);

    // Re-hash the downloaded bytes and confirm they match the pinned file.
    var digest: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(content, &digest, .{ .key = @as([32]u8, @splat(0)) });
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

test "download.tree expands tar.gz and zip archives through the system" {
    // SKIP: fetches from a remote server. Set `remote_download_tests_enabled`
    // to `true` at the top of this file to re-enable.
    if (!remote_download_tests_enabled) return error.SkipZigTest;

    const blobs = [_]struct {
        url: []const u8,
        format: download.ArchiveFormat,
        compression: download.CompressionFormat,
        cid: stores.CID,
    }{
        .{
            .url = "https://github.com/blobcache/blobcache/archive/refs/tags/v0.8.0.zip",
            .format = .ZIP,
            .compression = .NONE,
            .cid = cidFromHex("74bd14ec8f445e17f04f4eaca467e71eeac24ac3d6a12807b046262f73738f0e"),
        },
        .{
            .url = "https://github.com/blobcache/blobcache/archive/refs/tags/v0.8.0.tar.gz",
            .format = .TAR,
            .compression = .GZIP,
            .cid = cidFromHex("c51acaaf4a87f9c64acec333cfbf227f8dba18f931ba9b8088b26e5915f155d7"),
        },
    };

    for (blobs) |blob| {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();

        var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
        defer system.deinit();

        const rw = system.store.rw();
        const wo = rw.wo();

        var urls = [_][]const u8{blob.url};
        const tree_task = download.TreeTask{
            .urls = urls[0..],
            .hash = blob.cid,
            .algo = .BLAKE3,
            .format = blob.format,
            .compression = blob.compression,
        };

        const op_list = try myccanon.SmallString.init("download.tree");
        const input = try exec_root.task_marshaller.makeAnyValue(download.TreeTask, std.testing.io, wo, tree_task);

        const task = sys.Task{
            .op_name = op_list,
            .input = input,
        };

        const result = try system.spawn(rw.ro(), task);
        const job = result[1];

        const res = job.await() catch |err| {
            std.debug.print("download.tree job failed: {s}\n", .{@errorName(err)});
            return err;
        };
        const got = switch (res) {
            .ok => |v| v.value,
            .err => return error.Unexpected,
        };

        const root = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, rw.ro(), got);
        defer root.deinit(std.testing.allocator);

        // The archive must have been expanded into a multi-file tree, not a
        // single flat blob.
        try std.testing.expect(root.index.cumm_count > 5);
    }
}

test "download.oci_image pulls a container image from a mock registry" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();
    const wo = rw.wo();

    // Serve a tiny in-memory image from a local OCI registry so the pull is
    // hermetic and deterministic: manifest, config blob, and one layer blob
    // are all served by digest and content-verified end to end.
    var reg = try oci_mock.MockRegistry.init(std.testing.allocator, std.testing.io, "127.0.0.1");
    defer reg.deinit();
    try reg.start();

    const image_task = download.OCIImageTask{
        .url = reg.v2_base,
        .repo = "library/test",
        .hash = runtimeCidFromHex(reg.manifest_digest),
        .algo = "sha256",
    };

    const op_list = try myccanon.SmallString.init("download.oci_image");
    const input = try exec_root.task_marshaller.makeAnyValue(download.OCIImageTask, std.testing.io, wo, image_task);

    const task = sys.Task{
        .op_name = op_list,
        .input = input,
    };

    const result = try system.spawn(rw.ro(), task);
    const job = result[1];

    const res = try job.await();
    const got = switch (res) {
        .ok => |v| v.value,
        .err => |e| {
            const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };
            const f = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, std.testing.io, std.testing.allocator, rw.ro(), e);
            std.debug.print("download.oci_image failed: {s}: {s}\n", .{ f.code, f.message });
            return error.Unexpected;
        },
    };
    const root = try exec_root.task_marshaller.unwrapAnyValue(wantfs.Segment, std.testing.io, std.testing.allocator, rw.ro(), got);
    defer root.deinit(std.testing.allocator);

    // The pull must have produced a valid OCI image layout.
    var files = try collectTree(std.testing.allocator, std.testing.io, rw.ro(), root);
    defer freeFiles(&files);

    // oci-layout marks a 1.0.0 OCI image layout.
    const oci_layout = findFile(files, "oci-layout") orelse return error.MissingOciLayout;
    try std.testing.expectEqualStrings("{\"imageLayoutVersion\":\"1.0.0\"}", oci_layout.data.items);

    // index.json is a parseable OCI image index describing the image manifest.
    const index_file = findFile(files, "index.json") orelse return error.MissingIndexJson;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, index_file.data.items, .{});
    defer parsed.deinit();
    const index_obj = switch (parsed.value) {
        .object => |o| o,
        else => return error.IndexNotAnObject,
    };
    try std.testing.expectEqual(@as(i64, 2), index_obj.get("schemaVersion").?.integer);
    const manifests_arr = switch (index_obj.get("manifests").?) {
        .array => |a| a,
        else => return error.IndexManifestsNotAnArray,
    };
    try std.testing.expectEqual(@as(usize, 1), manifests_arr.items.len);
    const descriptor = switch (manifests_arr.items[0]) {
        .object => |o| o,
        else => return error.IndexDescriptorNotAnObject,
    };
    try std.testing.expectEqualStrings("application/vnd.oci.image.manifest.v1+json", descriptor.get("mediaType").?.string);
    const manifest_digest = descriptor.get("digest").?.string;
    if (!std.mem.startsWith(u8, manifest_digest, "sha256:")) return error.IndexDigestNotSha256;
    const manifest_size = descriptor.get("size").?.integer;

    // Exactly the manifest, config, and one layer blob, plus both metadata
    // files and the two layout directories (blobs, blobs/sha256): seven
    // entries in the layout tree.
    try std.testing.expectEqual(@as(usize, 7), files.items.len);

    // Every blob lives at blobs/sha256/<hex> and its content hashes to that
    // path, and the descriptor's manifest blob matches what was served.
    var blob_saw_manifest = false;
    for (files.items) |f| {
        const prefix = "blobs/sha256/";
        if (!std.mem.startsWith(u8, f.path, prefix)) continue;
        // The layout directory's own entry ends in '/' and has no digest.
        if (std.mem.endsWith(u8, f.path, "/")) continue;
        try std.testing.expectEqual(@as(usize, 64), f.path.len - prefix.len);

        var hex_buf: [64]u8 = undefined;
        const hex = oci.cidToHex(@as(stores.CID, @bitCast(sha256(f.data.items))), &hex_buf);
        try std.testing.expectEqualStrings(f.path[prefix.len..], hex);

        if (std.mem.eql(u8, f.path[prefix.len..], manifest_digest["sha256:".len..])) {
            blob_saw_manifest = true;
            try std.testing.expectEqualStrings(reg.manifest, f.data.items);
            try std.testing.expectEqual(@as(i64, @intCast(f.data.items.len)), manifest_size);
        }
    }
    try std.testing.expect(blob_saw_manifest);
}

// sha256 returns the raw SHA-256 digest of `data` as a 32-byte value.
fn sha256(data: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return digest;
}

// TestFile is one regular file read out of a wantfs Segment: its path and owned
// content bytes.
const TestFile = struct {
    path: []u8,
    data: std.array_list.Managed(u8),
};

// collectTree reads every file in `seg` out of the store as owned
// path/content pairs, in the segment's path order.
fn collectTree(allocator: std.mem.Allocator, io: std.Io, ro: stores.RO, seg: wantfs.Segment) !std.array_list.Managed(TestFile) {
    var files = std.array_list.Managed(TestFile).init(allocator);
    errdefer freeFiles(&files);

    var it = try wantfs.Iter.init(io, allocator, ro, seg, .{});
    defer it.deinit();

    var cur: ?*TestFile = null;
    while (try it.next(io)) |entry| {
        switch (entry.value) {
            .info => {
                const f = try files.addOne();
                f.* = .{ .path = try allocator.dupe(u8, entry.key.path), .data = std.array_list.Managed(u8).init(allocator) };
                cur = f;
            },
            .extent => |ext| {
                const f = cur orelse return error.ExtentWithoutFile;
                const start = f.data.items.len;
                try f.data.resize(start + ext.len);
                const got = try ro.get(io, ext.ref, f.data.items[start..]);
                if (got != ext.len) return error.ShortRead;
            },
        }
    }
    return files;
}

// freeFiles releases every owned path and data buffer in `files`, then the
// list itself.
fn freeFiles(files: *std.array_list.Managed(TestFile)) void {
    for (files.items) |f| {
        files.allocator.free(f.path);
        f.data.deinit();
    }
    files.deinit();
}

// findFile returns the file in `files` whose path equals `path`, or null.
fn findFile(files: std.array_list.Managed(TestFile), path: []const u8) ?*TestFile {
    for (files.items) |*f| {
        if (std.mem.eql(u8, f.path, path)) return f;
    }
    return null;
}

// runtimeCidFromHex parses a 64-character hex digest into a CID at runtime
// (cidFromHex is comptime-only). Byte order matches cidFromHex.
fn runtimeCidFromHex(hex: []const u8) stores.CID {
    var out: [32]u8 = undefined;
    for (0..32) |i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch unreachable;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch unreachable;
        out[i] = (hi << 4) | lo;
    }
    return @bitCast(out);
}

// cidFromSha1Hex builds the CID encoding for a 40-character git sha1 hex
// string: the 20 digest bytes followed by 12 zero bytes, matching the
// executor's looksLikeSHA1 convention.
fn cidFromSha1Hex(hex: []const u8) stores.CID {
    var out: [32]u8 = @splat(0);
    for (0..20) |i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch unreachable;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch unreachable;
        out[i] = (hi << 4) | lo;
    }
    return @bitCast(out);
}

// sha1Cid returns the CID of `data`'s SHA-1 digest: the 20 digest bytes in
// the leading bytes with a zero tail.
fn sha1Cid(data: []const u8) stores.CID {
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(data, &digest, .{});
    var out: [32]u8 = @splat(0);
    @memcpy(out[0..20], &digest);
    return @bitCast(out);
}

// runGit runs one git subcommand in `dir`, failing the test on a nonzero exit.
fn runGit(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, args: []const []const u8) !void {
    var argv: [16][]const u8 = undefined;
    argv[0] = "git";
    std.debug.assert(args.len + 1 <= argv.len);
    @memcpy(argv[1 .. 1 + args.len], args);

    const res = try std.process.run(alloc, io, .{ .argv = argv[0 .. 1 + args.len], .cwd = .{ .dir = dir } });
    defer {
        alloc.free(res.stdout);
        alloc.free(res.stderr);
    }
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("git {s} failed:\n{s}\n", .{ args[0], res.stderr });
        return error.GitCommandFailed;
    }
}

// xzTar is a tiny xz-compressed tar archive (two files: hello.txt and
// sub/nested.txt) used to exercise extractTar's xz path hermetically.
const xzTar = [_]u8{
    0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00, 0x00, 0x04, 0xe6, 0xd6, 0xb4, 0x46, 0x04, 0xc0, 0xc7, 0x01, 0x80, 0x50, 0x21, 0x01, 0x16, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x87, 0x11, 0x2e, 0xd3, 0xe0, 0x27, 0xff, 0x00, 0xbf, 0x5d, 0x00, 0x17, 0x0b, 0xbc, 0x1c, 0x7d, 0x01, 0x95, 0xc0, 0x1d, 0x4a, 0x46, 0x9c, 0x1c, 0xc4, 0xff, 0x2e, 0xbb, 0x9d, 0xe1, 0x60, 0x1e, 0x2c, 0x37, 0xd2, 0x1a, 0xc2, 0x11, 0xde, 0x67, 0x71, 0xd2, 0x74, 0x96, 0xdc, 0x6d, 0x96, 0xfb, 0xb4, 0x18, 0x82, 0xc6, 0xb4, 0x0a, 0xce, 0x8e, 0xdd, 0x21, 0x4d, 0xc3, 0xb6, 0xfa, 0x49, 0xc5, 0x1f, 0x10, 0x46, 0x00, 0xf8, 0x68, 0x3d, 0x98, 0xcb, 0x84, 0x82, 0x44, 0xcb, 0x9d, 0xbf, 0x93, 0x95, 0x1c, 0xc9, 0xa9, 0x7e, 0x81, 0xd5, 0xfb, 0x71, 0x8c, 0x24, 0x08, 0x7c, 0xad, 0x10, 0x40, 0xab, 0xb6, 0xb3, 0xeb, 0x5a, 0x7a, 0x50, 0xf8, 0x0d, 0x75, 0xe8, 0x28, 0x9b, 0xb1, 0xbf, 0xe9, 0x89, 0x08, 0xbf, 0xd7, 0xcb, 0xe3, 0x0d, 0x46, 0xfa, 0x6e, 0x89, 0x77, 0x04, 0x79, 0x15, 0x6c, 0x40, 0xce, 0x4d, 0x34, 0x3a, 0x53, 0x8c, 0xff, 0x08, 0x8b, 0xf5, 0x03, 0x05, 0xa2, 0x44, 0xe7, 0xb2, 0x3c, 0x42, 0x6e, 0xe8, 0xce, 0x29, 0x6e, 0x59, 0x4e, 0xba, 0x47, 0x81, 0x88, 0xed, 0x2f, 0x3a, 0x92, 0x33, 0x66, 0xa0, 0x09, 0xaf, 0x8b, 0x57, 0x00, 0xa4, 0xdf, 0x12, 0x9d, 0x2b, 0xb1, 0x16, 0x6c, 0xdb, 0x2f, 0xc4, 0xf4, 0x9e, 0xb9, 0x50, 0xf1, 0xbb, 0x9f, 0x36, 0x42, 0x15, 0x1f, 0x18, 0x08, 0xfb, 0x94, 0x78, 0xff, 0x99, 0x11, 0x3b, 0x00, 0x00, 0x00, 0xd8, 0x14, 0x34, 0x10, 0xac, 0x4f, 0xa8, 0x72, 0x00, 0x01, 0xe3, 0x01, 0x80, 0x50, 0x00, 0x00, 0xca, 0x0c, 0x00, 0xef, 0xb1, 0xc4, 0x67, 0xfb, 0x02, 0x00, 0x00, 0x00, 0x00, 0x04, 0x59, 0x5a,
};

// zstdTar is the same tar archive compressed with zstd, exercising the zstd
// path of extractTar.
const zstdTar = [_]u8{
    0x28, 0xb5, 0x2f, 0xfd, 0x64, 0x00, 0x27, 0x6d, 0x05, 0x00, 0x02, 0x47, 0x16, 0x17, 0x80, 0x35, 0x6e, 0x01, 0x2f, 0x33, 0xec, 0x63, 0x1b, 0x91, 0x61, 0x06, 0x86, 0xf5, 0x0a, 0x11, 0x89, 0xea, 0x2c, 0x56, 0xce, 0x95, 0x01, 0x41, 0x33, 0xd5, 0xac, 0x11, 0x99, 0xce, 0x9a, 0x54, 0xa8, 0x7e, 0x8a, 0x21, 0xdd, 0xeb, 0x70, 0xbc, 0x42, 0x82, 0x62, 0xb9, 0x06, 0xc8, 0x27, 0x2e, 0x5a, 0xd5, 0xd5, 0x5d, 0x84, 0x1d, 0x68, 0xd2, 0xd6, 0x52, 0x46, 0x21, 0x68, 0x10, 0x4e, 0xc0, 0x4c, 0x27, 0xf4, 0x3b, 0x90, 0x13, 0xd9, 0xa0, 0xf4, 0x23, 0x3a, 0x3f, 0x46, 0x95, 0x0d, 0x2b, 0x9e, 0x93, 0x32, 0xa7, 0xff, 0xc7, 0x42, 0x02, 0x1d, 0x00, 0xfd, 0x5b, 0xba, 0x7a, 0xf8, 0x04, 0x2a, 0x60, 0x40, 0xd7, 0xbf, 0x30, 0x30, 0x06, 0x54, 0x02, 0xdd, 0x0d, 0x98, 0x25, 0xc0, 0x0a, 0x0a, 0xc1, 0x3c, 0x35, 0x40, 0x58, 0xa0, 0x0c, 0xa8, 0xea, 0x80, 0x39, 0x0a, 0x7c, 0x60, 0x9e, 0x74, 0x33, 0xa7, 0x86, 0x01, 0x63, 0x01, 0x44, 0x0b, 0xc0, 0x80, 0xca, 0x81, 0x8c, 0x07, 0x88, 0x0d, 0xfa, 0x62, 0x41, 0x81, 0x29, 0x69, 0x80, 0x82, 0xa1, 0x70, 0x00, 0x84, 0x3f, 0x00, 0xa9, 0xc1, 0x0b, 0x00, 0x93, 0x15, 0xcb, 0xf8, 0x04, 0x86, 0x7c, 0x92, 0xca, 0x70,
};

test "extractTar expands xz and zstd compressed archives" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();

    const rw = system.store.rw();

    // A bare Job is constructed (not spawned) solely to provide a Ctx; it owns
    // no resources (children/future/log writers are all empty), so `deinit` is
    // not required here — tmp.cleanup() reclaims the job directory.
    var job = try sys.Job.init(&system, null, .initReady(tmp.dir), rw.ro(), std.mem.zeroes(sys.Task), .{ .created_at = 0, .random = 0 }, try sys.hostCost());

    const cases = [_]struct {
        archive: []const u8,
        compression: download.CompressionFormat,
    }{
        .{ .archive = &xzTar, .compression = .XZ },
        .{ .archive = &zstdTar, .compression = .ZSTD },
    };

    for (cases) |case| {
        var jc = job.ctx();
        const root = try download.extractTar(&jc, case.archive, case.compression);
        defer root.deinit(jc.allocator);

        // ./hello.txt, ./sub/, ./sub/nested.txt, plus dir entries.
        try std.testing.expect(root.index.cumm_count >= 4);

        // extractTar normalizes tar names (no leading "./") and stores
        // directories with their trailing slash and the directory type bits,
        // so materialize and want.ls can tell them apart.
        var it = try wantfs.Iter.init(std.testing.io, std.testing.allocator, rw.ro(), root, .{});
        defer it.deinit();
        var saw_sub = false;
        var saw_nested = false;
        while (try it.next(std.testing.io)) |e| {
            if (e.key.end_at != 0) continue;
            if (std.mem.eql(u8, e.key.path, "sub/")) {
                try std.testing.expectEqual(@as(u32, 0o040000), e.value.info.mode & 0o170000);
                saw_sub = true;
            }
            if (std.mem.eql(u8, e.key.path, "sub/nested.txt")) saw_nested = true;
            try std.testing.expect(!std.mem.startsWith(u8, e.key.path, "./"));
        }
        try std.testing.expect(saw_sub);
        try std.testing.expect(saw_nested);
    }
}

// apkFixture is a minimal Alpine .apk: three concatenated gzip members
// (signature, .PKGINFO control metadata, and a payload tar) using POSIX PAX
// headers. extractApk must walk every member and skip the root control files.
const apkFixture = [_]u8{
    0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0xed, 0xcd, 0x31, 0x0a, 0xc2, 0x40,
    0x14, 0x04, 0xd0, 0xad, 0x3d, 0x85, 0x27, 0xf8, 0x24, 0xb8, 0xda, 0x5b, 0x89, 0x8d, 0x85, 0x39,
    0x41, 0x04, 0x11, 0x3b, 0xc9, 0x6e, 0xee, 0xef, 0x62, 0x25, 0xd6, 0x12, 0x10, 0xdf, 0x6b, 0x66,
    0x98, 0x66, 0x62, 0x38, 0x1e, 0x4e, 0x71, 0x1e, 0xf6, 0x51, 0xaf, 0xa5, 0xc6, 0x54, 0xc6, 0x78,
    0xcc, 0x97, 0xf4, 0x55, 0x5d, 0xb3, 0xcb, 0xf9, 0x95, 0xcd, 0x67, 0x36, 0xf9, 0xad, 0xb7, 0xbd,
    0xef, 0xf3, 0x76, 0x93, 0xd6, 0x5d, 0x5a, 0xc0, 0x5c, 0xea, 0x38, 0xb5, 0xfb, 0xf4, 0x9f, 0xca,
    0xfd, 0xb6, 0x4a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xfc, 0x9c, 0x27, 0xff,
    0x3d, 0xe9, 0xf7, 0x00, 0x28, 0x00, 0x00, 0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02,
    0xff, 0xed, 0xcd, 0x3d, 0x0a, 0xc2, 0x40, 0x18, 0x04, 0xd0, 0xaf, 0xf6, 0x14, 0x7b, 0x02, 0xd9,
    0xc0, 0x62, 0x2a, 0x5b, 0x45, 0x04, 0xf5, 0x0a, 0x01, 0x83, 0x85, 0x44, 0xc5, 0x9f, 0xfb, 0xbb,
    0xa4, 0x11, 0xec, 0x15, 0xc4, 0xf7, 0x9a, 0x19, 0xa6, 0x99, 0xe9, 0x6e, 0xbd, 0x5c, 0x6d, 0x16,
    0xdb, 0xf8, 0xa0, 0x5c, 0xcd, 0x4a, 0x19, 0xb3, 0x7a, 0xcf, 0x9c, 0x9b, 0xf6, 0xd5, 0xc7, 0xbd,
    0xcd, 0xa5, 0x89, 0x94, 0xe3, 0x0b, 0x1e, 0xb7, 0x7b, 0x77, 0xad, 0x97, 0xf1, 0x9f, 0x2e, 0xc7,
    0xc3, 0xa9, 0x1b, 0xfa, 0x34, 0x4f, 0xfb, 0x7e, 0x38, 0x4f, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x80, 0xdf, 0xf0, 0x04, 0x34, 0x5a, 0x91, 0x0b, 0x00, 0x28, 0x00, 0x00, 0x1f,
    0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0xed, 0xd1, 0x41, 0x0a, 0xc2, 0x30, 0x10,
    0x40, 0xd1, 0x59, 0x7b, 0x8a, 0x9c, 0xa0, 0x6d, 0xd2, 0x24, 0x3d, 0x4f, 0xc5, 0x82, 0x62, 0x24,
    0xd2, 0x98, 0xfb, 0x3b, 0xb8, 0x53, 0x74, 0x99, 0xa2, 0xf8, 0x1f, 0x0c, 0x33, 0xbb, 0x59, 0xfc,
    0x5a, 0xd6, 0x5e, 0x1a, 0x1b, 0xd4, 0x14, 0xc2, 0x63, 0xab, 0xd7, 0xfd, 0xe6, 0x8e, 0x21, 0x44,
    0x31, 0x41, 0x36, 0x50, 0xcb, 0x6d, 0x5e, 0xf5, 0xa5, 0xfc, 0xa7, 0xaa, 0xfd, 0xd3, 0x69, 0xdf,
    0x7f, 0x57, 0xff, 0x69, 0x74, 0x9e, 0xfe, 0x5b, 0xf6, 0xd7, 0x39, 0x2c, 0x97, 0xdc, 0x95, 0xdc,
    0xd9, 0x16, 0xfd, 0xa3, 0xf7, 0x9f, 0xfb, 0x5b, 0xf7, 0xdc, 0xdf, 0x5a, 0x3f, 0x3a, 0x31, 0x03,
    0xfd, 0x9b, 0x3b, 0x2e, 0x29, 0x65, 0x33, 0x5f, 0xcf, 0x3b, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xc0, 0x0f, 0xba, 0x03, 0xff, 0xbf, 0x0f, 0x5a, 0x00, 0x28,
    0x00, 0x00,
};

test "extractApk expands every gzip member and skips root control metadata" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), std.testing.allocator));
    defer system.deinit();
    const rw = system.store.rw();
    var job = try sys.Job.init(&system, null, .initReady(tmp.dir), rw.ro(), std.mem.zeroes(sys.Task), .{ .created_at = 0, .random = 0 }, try sys.hostCost());
    var jc = job.ctx();
    const root = try download.extractApk(&jc, &apkFixture);
    defer root.deinit(jc.allocator);

    const data = try wantfs.readFileAlloc(std.testing.io, std.testing.allocator, rw.ro(), root, "usr/lib/libdemo.so.1");
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("hello apk\n", data);

    // The signature and .PKGINFO are control metadata, not installed files.
    var it = try wantfs.Iter.init(std.testing.io, std.testing.allocator, rw.ro(), root, .{});
    defer it.deinit();
    while (try it.next(std.testing.io)) |e| {
        try std.testing.expect(!std.mem.eql(u8, e.key.path, ".PKGINFO"));
        try std.testing.expect(!std.mem.startsWith(u8, e.key.path, ".SIGN."));
    }
}
