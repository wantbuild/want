const std = @import("std");
const sys = @import("sys");
const exec_root = @import("exec");
const stores = @import("stores");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const github = @import("github.zig");
const mock_mod = @import("github_mock.zig");

/// File is one file for segment().
const File = struct { path: []const u8, data: []const u8 };

/// segment writes `files` (strictly increasing paths) into `wo` and returns
/// the resulting tree.
fn segment(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, files: []const File) !wantfs.Segment {
    var w = try wantfs.Writer.init(alloc, wo);
    defer w.deinit();
    for (files) |f| try w.putFile(io, f.path, 0o100644, f.data);
    return (try w.flush(io)).clone(std.testing.allocator);
}

/// credsPort interns a `.secrets` map carrying `token` under the GITHUB_TOKEN
/// key.
fn credsPort(system: *sys.System, alloc: std.mem.Allocator, token: []const u8) !sys.System.MycPort {
    var map = std.StringHashMap([]const u8).init(alloc);
    defer map.deinit();
    try map.put(github.token_key, token);
    return system.add_port(.{ .secrets = map });
}

/// spawnUpload schedules the release upload op for `task` as a root job.
fn spawnUpload(system: *sys.System, task: github.ReleaseUploadTask) !*sys.Job {
    const rw = system.store.rw();
    const op = try myccanon.SmallString.init(github.OP_PUSH_GITHUB_RELEASE);
    const input = try exec_root.task_marshaller.makeAnyValue(github.ReleaseUploadTask, system.io, rw.wo(), task);
    const spawned = try system.spawn(rw.ro(), .{ .op_name = op, .input = input });
    return spawned[1];
}

/// failure is the unmarshalled shape of a job's Failure payload.
const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };

/// expectFailure unwraps a failed job result's Failure, checks its code, and
/// returns its message (owned by `alloc`).
fn expectFailure(system: *sys.System, alloc: std.mem.Allocator, val: myc.AnyValue, code: []const u8) ![]const u8 {
    const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, system.io, alloc, system.store.rw().ro(), val);
    try std.testing.expectEqualStrings(code, fail.code);
    return fail.message;
}

test "github release upload uploads every file as an asset" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var mock = try mock_mod.MockServer.init(alloc, io, "127.0.0.1");
    mock.existing_assets = &.{"SHA256SUMS"};
    defer mock.deinit();
    try mock.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    exec_root.Executor.concrete(system.execs).io_exec.github_api_base = mock.base();

    const rw = system.store.rw();
    const files = [_]File{
        .{ .path = "SHA256SUMS", .data = "abc123" },
        .{ .path = "release notes.txt", .data = "notes" },
        .{ .path = "tool.tar.gz", .data = "tarball" },
    };
    const assets = try segment(io, aalloc, rw.wo(), &files);
    defer assets.deinit(std.testing.allocator);
    const port = try credsPort(&system, aalloc, "test-token");
    defer system.drop_port(port);

    const job = try spawnUpload(&system, .{
        .owner = "acme",
        .repo = "proj",
        .tag = "v1.0.0",
        .assets = assets,
        .secrets = port,
    });
    const res = try job.await();
    const val = switch (res) {
        .ok => |v| v.value,
        .err => |e| {
            const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, io, aalloc, rw.ro(), e);
            std.debug.print("unexpected failure: {s}: {s}\n", .{ fail.code, fail.message });
            return error.UnexpectedFailure;
        },
    };

    const upload = try system.unwrapAnyValue(github.ReleaseUpload, io, aalloc, val);
    try std.testing.expectEqualStrings("acme", upload.owner);
    try std.testing.expectEqualStrings("proj", upload.repo);
    try std.testing.expectEqualStrings("v1.0.0", upload.tag);
    try std.testing.expectEqual(@as(u64, 1), upload.release_id);
    try std.testing.expectEqual(@as(usize, 3), upload.assets.len);
    // Assets come back in upload order: sorted by name.
    try std.testing.expectEqualStrings("SHA256SUMS", upload.assets[0].name);
    try std.testing.expectEqual(@as(u64, 6), upload.assets[0].size);
    try std.testing.expectEqualStrings("application/octet-stream", upload.assets[0].content_type);
    try std.testing.expectEqualStrings("release notes.txt", upload.assets[1].name);
    try std.testing.expectEqual(@as(u64, 5), upload.assets[1].size);
    try std.testing.expectEqualStrings("text/plain", upload.assets[1].content_type);
    try std.testing.expectEqualStrings("tool.tar.gz", upload.assets[2].name);
    try std.testing.expectEqual(@as(u64, 7), upload.assets[2].size);
    try std.testing.expectEqualStrings("application/gzip", upload.assets[2].content_type);
    try std.testing.expect(upload.assets[0].id < upload.assets[1].id);
    try std.testing.expect(upload.assets[1].id < upload.assets[2].id);

    const requests = mock.requests.items;

    // The release is resolved by tag with the account token.
    const tag_req = mock_mod.Request.find(requests, .GET, "/repos/acme/proj/releases/tags/v1.0.0") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer test-token", tag_req.authorization);

    // The pre-existing SHA256SUMS asset is deleted before the re-upload.
    const delete_req = mock_mod.Request.find(requests, .DELETE, "/repos/acme/proj/releases/assets/50") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer test-token", delete_req.authorization);

    // Every file is uploaded with its bytes, content type, and a
    // percent-encoded name in the query.
    const sums_req = findUpload(requests, "SHA256SUMS") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer test-token", sums_req.authorization);
    try std.testing.expectEqualStrings("application/octet-stream", sums_req.content_type);
    try std.testing.expectEqualStrings("abc123", sums_req.body);

    const notes_req = findUpload(requests, "release%20notes.txt") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("text/plain", notes_req.content_type);
    try std.testing.expectEqualStrings("notes", notes_req.body);

    const tool_req = findUpload(requests, "tool.tar.gz") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("application/gzip", tool_req.content_type);
    try std.testing.expectEqualStrings("tarball", tool_req.body);

    // The delete must precede the replacement upload.
    const delete_index = indexOfRequest(requests, delete_req);
    const sums_index = indexOfRequest(requests, sums_req);
    try std.testing.expect(delete_index < sums_index);
}

test "github release client resolves the tag and encodes upload names" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var mock = try mock_mod.MockServer.init(alloc, io, "127.0.0.1");
    defer mock.deinit();
    try mock.start();

    var client = github.Client.init(aalloc, io, mock.base(), "test-token");

    // A tag with a slash arrives as one percent-encoded path segment, and the
    // upload_url template suffix is stripped.
    const release = try client.releaseByTag("acme", "proj", "release/1");
    try std.testing.expectEqual(@as(u64, 1), release.id);
    try std.testing.expectEqualStrings("release/1", release.tag_name);
    try std.testing.expectEqualStrings("http://", release.upload_url[0.."http://".len]);
    try std.testing.expect(std.mem.indexOf(u8, release.upload_url, "{") == null);

    const tag_req = mock_mod.Request.find(mock.requests.items, .GET, "/releases/tags/release%2F1") orelse return error.MissingRequest;
    try std.testing.expect(std.mem.endsWith(u8, tag_req.target, "/repos/acme/proj/releases/tags/release%2F1"));

    // The asset name is percent-encoded into the upload target, and the
    // response's asset is parsed back.
    const asset = try client.uploadAsset(release, "my tool.bin", "application/octet-stream", "bytes");
    try std.testing.expectEqualStrings("my tool.bin", asset.name);
    try std.testing.expectEqual(@as(u64, 5), asset.size);
    try std.testing.expectEqualStrings("application/octet-stream", asset.content_type);

    const up_req = findUpload(mock.requests.items, "my%20tool.bin") orelse return error.MissingRequest;
    try std.testing.expect(std.mem.endsWith(u8, up_req.target, "/repos/acme/proj/releases/1/assets?name=my%20tool.bin"));
    try std.testing.expectEqualStrings("bytes", up_req.body);

    // No existing asset by that name: findAsset answers null after listing.
    try std.testing.expectEqual(@as(?u64, null), try client.findAsset("acme", "proj", release.id, "missing.bin"));
}

test "github release upload rejects nested files and empty directories" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const port = try credsPort(&system, aalloc, "test-token");
    defer system.drop_port(port);

    const nested = try segment(io, aalloc, rw.wo(), &.{.{ .path = "sub/file.bin", .data = "x" }});
    defer nested.deinit(std.testing.allocator);
    const nested_job = try spawnUpload(&system, .{
        .owner = "acme",
        .repo = "proj",
        .tag = "v1",
        .assets = nested,
        .secrets = port,
    });
    const nested_res = try nested_job.await();
    const nested_val = switch (nested_res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    _ = try expectFailure(&system, aalloc, nested_val, "NestedAsset");

    const empty = try segment(io, aalloc, rw.wo(), &.{});
    defer empty.deinit(std.testing.allocator);
    const empty_job = try spawnUpload(&system, .{
        .owner = "acme",
        .repo = "proj",
        .tag = "v1",
        .assets = empty,
        .secrets = port,
    });
    const empty_res = try empty_job.await();
    const empty_val = switch (empty_res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    _ = try expectFailure(&system, aalloc, empty_val, "NoAssets");
}

test "github release upload requires the GITHUB_TOKEN map" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const assets = try segment(io, aalloc, rw.wo(), &.{.{ .path = "index.html", .data = "hi" }});
    defer assets.deinit(std.testing.allocator);

    // A map without the token key fails before any network call, and the
    // message names the preferred --secrets solution.
    var other = std.StringHashMap([]const u8).init(aalloc);
    defer other.deinit();
    try other.put("OTHER_TOKEN", "x");
    const other_port = try system.add_port(.{ .secrets = other });
    defer system.drop_port(other_port);

    const missing_job = try spawnUpload(&system, .{
        .owner = "acme",
        .repo = "proj",
        .tag = "v1",
        .assets = assets,
        .secrets = other_port,
    });
    const missing_res = try missing_job.await();
    const missing_val = switch (missing_res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    const message = try expectFailure(&system, aalloc, missing_val, "MissingGithubToken");
    try std.testing.expect(std.mem.indexOf(u8, message, "--secrets github:") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, ".GITHUB_TOKEN") != null);

    // A raw .secret port is bytes with nowhere to carry the key: the op
    // requires the map.
    const raw = try system.add_port(.{ .secret = "test-token" });
    defer system.drop_port(raw);
    const raw_job = try spawnUpload(&system, .{
        .owner = "acme",
        .repo = "proj",
        .tag = "v1",
        .assets = assets,
        .secrets = raw,
    });
    const raw_res = try raw_job.await();
    const raw_val = switch (raw_res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    _ = try expectFailure(&system, aalloc, raw_val, "InvalidSecretsPort");
}

test "github release upload surfaces API errors" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var mock = try mock_mod.MockServer.init(alloc, io, "127.0.0.1");
    mock.fail_release = true;
    defer mock.deinit();
    try mock.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    exec_root.Executor.concrete(system.execs).io_exec.github_api_base = mock.base();

    const rw = system.store.rw();
    const assets = try segment(io, aalloc, rw.wo(), &.{.{ .path = "app.bin", .data = "x" }});
    defer assets.deinit(std.testing.allocator);
    const port = try credsPort(&system, aalloc, "test-token");
    defer system.drop_port(port);

    const job = try spawnUpload(&system, .{
        .owner = "acme",
        .repo = "missing",
        .tag = "v1",
        .assets = assets,
        .secrets = port,
    });
    const res = try job.await();
    const val = switch (res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    const message = try expectFailure(&system, aalloc, val, "GithubApi");
    try std.testing.expect(std.mem.indexOf(u8, message, "404") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "Not Found") != null);
}

test "github release upload surfaces asset list API errors" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var mock = try mock_mod.MockServer.init(alloc, io, "127.0.0.1");
    mock.fail_assets = true;
    defer mock.deinit();
    try mock.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    exec_root.Executor.concrete(system.execs).io_exec.github_api_base = mock.base();

    const rw = system.store.rw();
    const assets = try segment(io, aalloc, rw.wo(), &.{.{ .path = "app.bin", .data = "x" }});
    defer assets.deinit(std.testing.allocator);
    const port = try credsPort(&system, aalloc, "test-token");
    defer system.drop_port(port);

    const job = try spawnUpload(&system, .{
        .owner = "acme",
        .repo = "proj",
        .tag = "v1",
        .assets = assets,
        .secrets = port,
    });
    const res = try job.await();
    const val = switch (res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    const message = try expectFailure(&system, aalloc, val, "GithubApi");
    try std.testing.expect(std.mem.indexOf(u8, message, "500") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "Internal Server Error") != null);
}

/// findUpload returns the recorded upload POST whose name query parameter is
/// exactly `encoded_name`.
fn findUpload(requests: []const mock_mod.Request, encoded_name: []const u8) ?*const mock_mod.Request {
    for (requests) |*r| {
        if (r.method != .POST) continue;
        const q = std.mem.indexOfScalar(u8, r.target, '?') orelse continue;
        const query = r.target[q + 1 ..];
        if (!std.mem.startsWith(u8, query, "name=")) continue;
        if (!std.mem.eql(u8, query["name=".len..], encoded_name)) continue;
        return r;
    }
    return null;
}

/// indexOfRequest returns the position of `needle` in `requests`.
fn indexOfRequest(requests: []const mock_mod.Request, needle: *const mock_mod.Request) usize {
    for (requests, 0..) |*r, i| {
        if (@intFromPtr(r) == @intFromPtr(needle)) return i;
    }
    return requests.len;
}
