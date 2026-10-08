const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const cloudflare = @import("cloudflare.zig");
const mock_mod = @import("cloudflare_mock.zig");

const project_ok = "{\"success\":true,\"result\":{\"name\":\"site\",\"production_branch\":\"main\"}}";
const deployment_ok = "{\"success\":true,\"result\":{\"id\":\"dep-1\",\"url\":\"https://abc123.site.pages.dev\",\"environment\":\"preview\",\"short_id\":\"abc12345\",\"project_name\":\"site\"}}";

/// File is one file for segment().
const File = struct { path: []const u8, data: []const u8 };

/// segment writes `files` (strictly increasing paths) into `wo` and returns
/// the resulting tree.
fn segment(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, files: []const File) !wantfs.Segment {
    var w = wantfs.Writer.init(alloc, wo);
    defer w.deinit();
    for (files) |f| try w.putFile(io, f.path, 0o100644, f.data);
    return w.flush(io);
}

/// tokenPort interns a `.secrets` map carrying `token` under the Pages token
/// key.
fn tokenPort(system: *sys.System, alloc: std.mem.Allocator, token: []const u8) !sys.System.MycPort {
    var map = std.StringHashMap([]const u8).init(alloc);
    defer map.deinit();
    try map.put(cloudflare.token_key, token);
    return system.add_port(.{ .secrets = map });
}

/// spawnDeploy schedules the Pages deploy op for `task` as a root job.
fn spawnDeploy(system: *sys.System, task: cloudflare.PagesDeployTask) !*sys.Job {
    const rw = system.fsstore.rw();
    const op = try myccanon.SmallString.init(cloudflare.OP_PAGES_DEPLOY);
    const input = try exec_root.task_marshaller.makeAnyValue(cloudflare.PagesDeployTask, system.io, rw.wo(), task);
    const spawned = try system.spawn(rw.ro(), .{ .op_name = op, .input = input });
    return spawned[1];
}

/// failure is the unmarshalled shape of a job's Failure payload.
const PlainFailure = struct { code: []const u8, message: []const u8, trace: []const u8 };

/// expectFailure unwraps a failed job result's Failure, checks its code, and
/// returns its message (owned by `alloc`).
fn expectFailure(system: *sys.System, alloc: std.mem.Allocator, val: myc.AnyValue, code: []const u8) ![]const u8 {
    const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, system.io, alloc, system.fsstore.rw().ro(), val);
    try std.testing.expectEqualStrings(code, fail.code);
    return fail.message;
}

test "cloudflare pages asset hashing and content types" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var client = cloudflare.Client.init(arena.allocator(), std.testing.io, cloudflare.default_api_base, "unused");

    // Empty contents with no extension hash the empty string: unkeyed
    // blake3(""), truncated to its first 16 bytes and hex encoded.
    const empty = try client.hashAsset("", "README");
    try std.testing.expectEqualStrings("af1349b9f5f9a1a6a0404dea36dcc949", &empty);

    // The extension is the basename's last-dot suffix, without the dot, so
    // the hash input is base64(contents) ++ extension.
    try std.testing.expectEqualStrings("text/html", client.contentType("docs/index.html"));
    try std.testing.expectEqualStrings("text/css", client.contentType("style.css"));
    try std.testing.expectEqualStrings("text/javascript", client.contentType("app.mjs"));
    try std.testing.expectEqualStrings("image/png", client.contentType("img/logo.png"));
    try std.testing.expectEqualStrings("application/octet-stream", client.contentType("Makefile"));
    try std.testing.expectEqualStrings("application/octet-stream", client.contentType(".hidden"));
    try std.testing.expectEqualStrings("application/gzip", client.contentType("archive.tar.gz"));
    try std.testing.expectEqualStrings("application/octet-stream", client.contentType("trailing."));
}

test "cloudflare pages deploy uploads assets and creates a preview deployment" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var mock = try mock_mod.MockServer.init(alloc, io, "127.0.0.1", project_ok, deployment_ok);
    defer mock.deinit();
    try mock.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(io, alloc));
    defer system.deinit();
    exec_root.Executor.concrete(system.execs).io_exec.pages_base = mock.base();

    const rw = system.fsstore.rw();
    const files = [_]File{
        .{ .path = "404.html", .data = "not found" },
        .{ .path = "assets/app.js", .data = "console.log(1)" },
        .{ .path = "assets/style.css", .data = "body{}" },
        .{ .path = "index.html", .data = "hello <b>world</b>" },
    };
    const assets = try segment(io, aalloc, rw.wo(), &files);
    const port = try tokenPort(&system, aalloc, "test-token");
    defer system.drop_port(port);

    const job = try spawnDeploy(&system, .{
        .account = "acct",
        .project = "site",
        .branch = "want-preview",
        .commit_message = "docs",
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

    const dep = try system.unwrapAnyValue(cloudflare.PagesDeployment, io, aalloc, val);
    try std.testing.expectEqualStrings("dep-1", dep.id);
    try std.testing.expectEqualStrings("https://abc123.site.pages.dev", dep.url);
    try std.testing.expectEqualStrings("preview", dep.environment);
    try std.testing.expectEqualStrings("abc12345", dep.short_id);
    try std.testing.expectEqualStrings("site", dep.project_name);

    // Every API token call carries the account token; asset calls carry the
    // short-lived upload JWT.
    const requests = mock.requests.items;
    const project_req = mock_mod.Request.find(requests, .GET, "/pages/projects/site") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer test-token", project_req.authorization);
    const token_req = mock_mod.Request.find(requests, .GET, "/upload-token") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer test-token", token_req.authorization);
    const missing_req = mock_mod.Request.find(requests, .POST, "/assets/check-missing") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer test-upload-jwt", missing_req.authorization);

    // The bucket carries every file base64 encoded with its content type and
    // hash key.
    const upload_req = mock_mod.Request.find(requests, .POST, "/assets/upload") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer test-upload-jwt", upload_req.authorization);
    try std.testing.expect(std.mem.indexOf(u8, upload_req.body, "\"base64\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, upload_req.body, "\"contentType\":\"text/html\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, upload_req.body, "\"contentType\":\"text/javascript\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, upload_req.body, "\"contentType\":\"text/css\"") != null);
    var b64_buf: [64]u8 = undefined;
    const index_b64 = std.base64.standard.Encoder.encode(&b64_buf, "hello <b>world</b>");
    try std.testing.expect(std.mem.indexOf(u8, upload_req.body, index_b64) != null);

    const upsert_req = mock_mod.Request.find(requests, .POST, "/upsert-hashes") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer test-upload-jwt", upsert_req.authorization);

    // The deployment request is multipart: a manifest of /path -> hash, the
    // preview branch, and the commit message.
    const deploy_req = mock_mod.Request.find(requests, .POST, "/deployments") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer test-token", deploy_req.authorization);
    try std.testing.expect(std.mem.indexOf(u8, deploy_req.body, "name=\"manifest\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, deploy_req.body, "name=\"branch\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, deploy_req.body, "want-preview") != null);
    try std.testing.expect(std.mem.indexOf(u8, deploy_req.body, "name=\"commit_message\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, deploy_req.body, "\r\ndocs") != null);

    var hasher = cloudflare.Client.init(aalloc, io, mock.base(), "unused");
    const index_hash = try hasher.hashAsset("hello <b>world</b>", "index.html");
    const want_manifest = try std.fmt.allocPrint(aalloc, "\"/index.html\":\"{s}\"", .{index_hash});
    try std.testing.expect(std.mem.indexOf(u8, deploy_req.body, want_manifest) != null);
}

test "cloudflare pages deploy refuses the production branch" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var mock = try mock_mod.MockServer.init(alloc, io, "127.0.0.1", project_ok, deployment_ok);
    defer mock.deinit();
    try mock.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(io, alloc));
    defer system.deinit();
    exec_root.Executor.concrete(system.execs).io_exec.pages_base = mock.base();

    const rw = system.fsstore.rw();
    const assets = try segment(io, aalloc, rw.wo(), &.{.{ .path = "index.html", .data = "hi" }});
    const port = try tokenPort(&system, aalloc, "test-token");
    defer system.drop_port(port);

    const job = try spawnDeploy(&system, .{
        .account = "acct",
        .project = "site",
        .branch = "main", // the project's production branch
        .assets = assets,
        .secrets = port,
    });
    const res = try job.await();
    const val = switch (res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    _ = try expectFailure(&system, aalloc, val, "ProductionBranch");
}

test "cloudflare pages deploy requires a token and rejects function files" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(io, alloc));
    defer system.deinit();

    const rw = system.fsstore.rw();
    const assets = try segment(io, aalloc, rw.wo(), &.{.{ .path = "index.html", .data = "hi" }});

    // An empty secrets map has no token: the op fails before any request.
    var empty = std.StringHashMap([]const u8).init(aalloc);
    defer empty.deinit();
    const no_token = try system.add_port(.{ .secrets = empty });
    defer system.drop_port(no_token);

    const job = try spawnDeploy(&system, .{
        .account = "acct",
        .project = "site",
        .branch = "want-preview",
        .assets = assets,
        .secrets = no_token,
    });
    const res = try job.await();
    const val = switch (res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    _ = try expectFailure(&system, aalloc, val, "MissingCloudflareToken");

    // Pages Functions files are out of scope for this static-only op.
    const fn_assets = try segment(io, aalloc, rw.wo(), &.{
        .{ .path = "404.html", .data = "not found" },
        .{ .path = "_worker.js", .data = "export default {}" },
    });
    const token = try tokenPort(&system, aalloc, "test-token");
    defer system.drop_port(token);
    const fn_job = try spawnDeploy(&system, .{
        .account = "acct",
        .project = "site",
        .branch = "want-preview",
        .assets = fn_assets,
        .secrets = token,
    });
    const fn_res = try fn_job.await();
    const fn_val = switch (fn_res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    _ = try expectFailure(&system, aalloc, fn_val, "UnsupportedPagesFile");
}

test "cloudflare pages deploy surfaces API errors" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    const project_err = "{\"success\":false,\"errors\":[{\"code\":8000007,\"message\":\"project not found\"}],\"result\":null}";
    var mock = try mock_mod.MockServer.init(alloc, io, "127.0.0.1", project_err, deployment_ok);
    defer mock.deinit();
    try mock.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(io, alloc));
    defer system.deinit();
    exec_root.Executor.concrete(system.execs).io_exec.pages_base = mock.base();

    const rw = system.fsstore.rw();
    const assets = try segment(io, aalloc, rw.wo(), &.{.{ .path = "index.html", .data = "hi" }});
    const port = try tokenPort(&system, aalloc, "test-token");
    defer system.drop_port(port);

    const job = try spawnDeploy(&system, .{
        .account = "acct",
        .project = "missing",
        .branch = "want-preview",
        .assets = assets,
        .secrets = port,
    });
    const res = try job.await();
    const val = switch (res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    const message = try expectFailure(&system, aalloc, val, "CloudflareApi");
    try std.testing.expect(std.mem.indexOf(u8, message, "8000007: project not found") != null);
}
