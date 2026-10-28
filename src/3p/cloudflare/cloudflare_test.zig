const std = @import("std");
const sys = @import("sys");
const exec_root = @import("exec");
const stores = @import("stores");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const cloudflare = @import("cloudflare.zig");
const mock_mod = @import("cloudflare_mock.zig");

const deployment_ok = "{\"success\":true,\"result\":{\"id\":\"dep-1\",\"url\":\"https://abc123.site.pages.dev\",\"environment\":\"preview\",\"short_id\":\"abc12345\",\"project_name\":\"site\"}}";
const production_ok = "{\"success\":true,\"result\":{\"id\":\"dep-2\",\"url\":\"https://def456.site.pages.dev\",\"environment\":\"production\",\"short_id\":\"def45678\",\"project_name\":\"site\"}}";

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

/// credsPort interns a `.secrets` map carrying `account` under the account
/// key and `token` under the Pages token key.
fn credsPort(system: *sys.System, alloc: std.mem.Allocator, account: []const u8, token: []const u8) !sys.System.MycPort {
    var map = std.StringHashMap([]const u8).init(alloc);
    defer map.deinit();
    try map.put(cloudflare.account_key, account);
    try map.put(cloudflare.token_key, token);
    return system.add_port(.{ .secrets = map });
}

/// spawnDeploy schedules the Pages deploy op for `task` as a root job.
fn spawnDeploy(system: *sys.System, task: cloudflare.PagesDeployTask) !*sys.Job {
    const rw = system.store.rw();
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
    const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, system.io, alloc, system.store.rw().ro(), val);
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

    var mock = try mock_mod.MockServer.init(alloc, io, "127.0.0.1", deployment_ok);
    defer mock.deinit();
    try mock.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    exec_root.Executor.concrete(system.execs).io_exec.pages_base = mock.base();

    const rw = system.store.rw();
    const files = [_]File{
        .{ .path = "404.html", .data = "not found" },
        .{ .path = "assets/app.js", .data = "console.log(1)" },
        .{ .path = "assets/style.css", .data = "body{}" },
        .{ .path = "index.html", .data = "hello <b>world</b>" },
    };
    const assets = try segment(io, aalloc, rw.wo(), &files);
    defer assets.deinit(std.testing.allocator);
    const port = try credsPort(&system, aalloc, "acct", "test-token");
    defer system.drop_port(port);

    const job = try spawnDeploy(&system, .{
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
    // short-lived upload JWT. The account comes from the secrets map, so
    // every API path names "acct".
    const requests = mock.requests.items;
    const token_req = mock_mod.Request.find(requests, .GET, "/upload-token") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer test-token", token_req.authorization);
    try std.testing.expect(std.mem.indexOf(u8, token_req.target, "/accounts/acct/pages/projects/site/") != null);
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
    try std.testing.expect(std.mem.indexOf(u8, deploy_req.target, "/accounts/acct/pages/projects/site/deployments") != null);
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

test "cloudflare pages deploy with an empty branch deploys production" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var mock = try mock_mod.MockServer.init(alloc, io, "127.0.0.1", production_ok);
    defer mock.deinit();
    try mock.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    exec_root.Executor.concrete(system.execs).io_exec.pages_base = mock.base();

    const rw = system.store.rw();
    const assets = try segment(io, aalloc, rw.wo(), &.{.{ .path = "index.html", .data = "hi" }});
    defer assets.deinit(std.testing.allocator);
    const port = try credsPort(&system, aalloc, "acct", "test-token");
    defer system.drop_port(port);

    const job = try spawnDeploy(&system, .{
        .project = "site",
        .branch = "", // the project's production branch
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
    try std.testing.expectEqualStrings("dep-2", dep.id);
    try std.testing.expectEqualStrings("production", dep.environment);

    // An empty branch sends no branch part: Cloudflare then deploys to the
    // project's production branch, which is how a production deployment is
    // requested.
    const deploy_req = mock_mod.Request.find(mock.requests.items, .POST, "/deployments") orelse return error.MissingRequest;
    try std.testing.expect(std.mem.indexOf(u8, deploy_req.body, "name=\"manifest\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, deploy_req.body, "name=\"branch\"") == null);
}

test "cloudflare pages deploy requires the account and token map" {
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

    // A map with only the token has no account id.
    var token_only = std.StringHashMap([]const u8).init(aalloc);
    defer token_only.deinit();
    try token_only.put(cloudflare.token_key, "test-token");
    const no_account = try system.add_port(.{ .secrets = token_only });
    defer system.drop_port(no_account);

    const account_job = try spawnDeploy(&system, .{
        .project = "site",
        .branch = "want-preview",
        .assets = assets,
        .secrets = no_account,
    });
    const account_res = try account_job.await();
    const account_val = switch (account_res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    _ = try expectFailure(&system, aalloc, account_val, "MissingCloudflareAccount");

    // A map with only the account has no token.
    var account_only = std.StringHashMap([]const u8).init(aalloc);
    defer account_only.deinit();
    try account_only.put(cloudflare.account_key, "acct");
    const no_token = try system.add_port(.{ .secrets = account_only });
    defer system.drop_port(no_token);

    const token_job = try spawnDeploy(&system, .{
        .project = "site",
        .branch = "want-preview",
        .assets = assets,
        .secrets = no_token,
    });
    const token_res = try token_job.await();
    const token_val = switch (token_res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    _ = try expectFailure(&system, aalloc, token_val, "MissingCloudflareToken");

    // A raw .secret port is bytes with nowhere to carry an account: the op
    // requires the map.
    const raw = try system.add_port(.{ .secret = "test-token" });
    defer system.drop_port(raw);
    const raw_job = try spawnDeploy(&system, .{
        .project = "site",
        .branch = "want-preview",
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

test "cloudflare pages deploy rejects function files" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    // Pages Functions files are out of scope for this static-only op.
    const rw = system.store.rw();
    const fn_assets = try segment(io, aalloc, rw.wo(), &.{
        .{ .path = "404.html", .data = "not found" },
        .{ .path = "_worker.js", .data = "export default {}" },
    });
    defer fn_assets.deinit(std.testing.allocator);
    const port = try credsPort(&system, aalloc, "acct", "test-token");
    defer system.drop_port(port);
    const fn_job = try spawnDeploy(&system, .{
        .project = "site",
        .branch = "want-preview",
        .assets = fn_assets,
        .secrets = port,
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

    const token_err = "{\"success\":false,\"errors\":[{\"code\":8000007,\"message\":\"project not found\"}],\"result\":null}";
    var mock = try mock_mod.MockServer.init(alloc, io, "127.0.0.1", deployment_ok);
    mock.upload_token_json = token_err;
    defer mock.deinit();
    try mock.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();
    exec_root.Executor.concrete(system.execs).io_exec.pages_base = mock.base();

    const rw = system.store.rw();
    const assets = try segment(io, aalloc, rw.wo(), &.{.{ .path = "index.html", .data = "hi" }});
    defer assets.deinit(std.testing.allocator);
    const port = try credsPort(&system, aalloc, "acct", "test-token");
    defer system.drop_port(port);

    const job = try spawnDeploy(&system, .{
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
