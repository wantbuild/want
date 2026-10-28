const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const oci = @import("oci");
const oci_mock = oci.oci_mock;
const push = @import("push_oci_image.zig");

const config_bytes = "{\"architecture\":\"amd64\",\"os\":\"linux\",\"test\":\"exec-push\"}";
const layer_bytes = "exec push layer bytes\n";

fn sha256HexOf(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// layoutSegment writes a minimal OCI image layout (index.json -> manifest ->
/// config + layer) into `wo` and returns its root.
fn layoutSegment(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO) !wantfs.Segment {
    const config_hex = sha256HexOf(config_bytes);
    const layer_hex = sha256HexOf(layer_bytes);

    const manifest = try std.fmt.allocPrint(
        alloc,
        "{{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\"," ++
            "\"config\":{{\"mediaType\":\"application/vnd.oci.image.config.v1+json\"," ++
            "\"digest\":\"sha256:{s}\",\"size\":{d}}}," ++
            "\"layers\":[{{\"mediaType\":\"application/vnd.oci.image.layer.v1.tar\"," ++
            "\"digest\":\"sha256:{s}\",\"size\":{d}}}]}}",
        .{ config_hex[0..], config_bytes.len, layer_hex[0..], layer_bytes.len },
    );
    defer alloc.free(manifest);
    const manifest_hex = sha256HexOf(manifest);

    const manifest_digest = try std.fmt.allocPrint(alloc, "sha256:{s}", .{manifest_hex});
    defer alloc.free(manifest_digest);
    const index = try oci.layoutIndex(alloc, manifest_digest, manifest.len);
    defer alloc.free(index);

    const Item = struct { hex: []const u8, data: []const u8 };
    var items = [_]Item{
        .{ .hex = config_hex[0..], .data = config_bytes },
        .{ .hex = layer_hex[0..], .data = layer_bytes },
        .{ .hex = manifest_hex[0..], .data = manifest },
    };
    std.mem.sort(Item, &items, {}, struct {
        fn lessThan(_: void, a: Item, b: Item) bool {
            return std.mem.order(u8, a.hex, b.hex) == .lt;
        }
    }.lessThan);

    var w = try wantfs.Writer.init(alloc, wo);
    defer w.deinit();
    try w.startFile(io, "blobs/", 0o040000 | 0o755);
    try w.startFile(io, "blobs/sha256/", 0o040000 | 0o755);
    for (items) |item| {
        const path = try std.fmt.allocPrint(alloc, "blobs/sha256/{s}", .{item.hex});
        defer alloc.free(path);
        try w.putFile(io, path, 0o100644, item.data);
    }
    try w.putFile(io, "index.json", 0o100644, index);
    try w.putFile(io, "oci-layout", 0o100644, "{\"imageLayoutVersion\":\"1.0.0\"}");
    return (try w.flush(io)).clone(std.testing.allocator);
}

/// credsPort interns a `.secrets` map carrying `username` under the push
/// op's username key and `password` under its password key.
fn credsPort(system: *sys.System, alloc: std.mem.Allocator, username: []const u8, password: []const u8) !sys.System.MycPort {
    var map = std.StringHashMap([]const u8).init(alloc);
    defer map.deinit();
    try map.put(push.username_key, username);
    try map.put(push.password_key, password);
    return system.add_port(.{ .secrets = map });
}

/// spawnPush schedules the io.push_oci_image op for `task` as a root job.
fn spawnPush(system: *sys.System, task: push.PushOCIImageTask) !*sys.Job {
    const rw = system.store.rw();
    const op = try myccanon.SmallString.init(push.OP_PUSH_OCI_IMAGE);
    const input = try exec_root.task_marshaller.makeAnyValue(push.PushOCIImageTask, system.io, rw.wo(), task);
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

test "push_oci_image pushes a layout, then skips everything the registry holds" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var mock = try oci_mock.MockRegistry.init(alloc, io, "127.0.0.1");
    defer mock.deinit();
    mock.require_creds = true;
    try mock.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const image = try layoutSegment(io, aalloc, rw.wo());
    defer image.deinit(std.testing.allocator);
    const port = try credsPort(&system, aalloc, "test-user", "test-pass");
    defer system.drop_port(port);

    var tags = [_][]const u8{ "v1", "latest" };
    const task = push.PushOCIImageTask{
        .url = mock.v2_base,
        .repo = "library/test",
        .tags = &tags,
        .image = image,
        .secrets = port,
    };

    const job = try spawnPush(&system, task);
    const res = try job.await();
    const val = switch (res) {
        .ok => |v| v.value,
        .err => |e| {
            const fail = try exec_root.task_marshaller.unwrapAnyValue(PlainFailure, io, aalloc, rw.ro(), e);
            std.debug.print("unexpected failure: {s}: {s}\n", .{ fail.code, fail.message });
            return error.UnexpectedFailure;
        },
    };

    const pushed = try system.unwrapAnyValue(oci.PushedImage, io, aalloc, val);
    try std.testing.expect(std.mem.startsWith(u8, pushed.digest, "sha256:"));
    try std.testing.expectEqual(@as(usize, 2), pushed.tags.len);
    try std.testing.expectEqual(@as(usize, 2), mock.blob_uploads);
    try std.testing.expectEqual(@as(usize, 3), mock.manifest_puts);
    try std.testing.expectEqualStrings(pushed.digest, mock.tags.get("v1").?);
    try std.testing.expectEqualStrings(pushed.digest, mock.tags.get("latest").?);

    // The registry's token endpoint required the Basic credentials and the
    // registry calls carried the bearer token it returned.
    const token_req = oci_mock.Request.find(mock.requests.items, .GET, "/token") orelse return error.MissingRequest;
    try std.testing.expect(std.mem.startsWith(u8, token_req.authorization, "Basic "));
    const upload_req = oci_mock.Request.find(mock.requests.items, .POST, "/blobs/uploads/") orelse return error.MissingRequest;
    try std.testing.expectEqualStrings("Bearer sekret", upload_req.authorization);

    // A second run is a no-op: the op has side effects, so its result is
    // never cached, and the registry already holds everything.
    const blobs_before = mock.blob_uploads;
    const manifests_before = mock.manifest_puts;
    const job2 = try spawnPush(&system, task);
    const res2 = try job2.await();
    try std.testing.expect(res2 == .ok);
    try std.testing.expectEqual(blobs_before, mock.blob_uploads);
    try std.testing.expectEqual(manifests_before, mock.manifest_puts);
}

test "push_oci_image requires the credentials map" {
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
    const image = try layoutSegment(io, aalloc, rw.wo());
    defer image.deinit(std.testing.allocator);

    // A map with only the username has no password.
    var user_only = std.StringHashMap([]const u8).init(aalloc);
    defer user_only.deinit();
    try user_only.put(push.username_key, "user");
    const no_pass = try system.add_port(.{ .secrets = user_only });
    defer system.drop_port(no_pass);

    const pass_job = try spawnPush(&system, .{
        .url = "http://127.0.0.1:1/v2/",
        .repo = "library/test",
        .tags = @constCast(&[_][]const u8{"latest"}),
        .image = image,
        .secrets = no_pass,
    });
    const pass_res = try pass_job.await();
    const pass_val = switch (pass_res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    _ = try expectFailure(&system, aalloc, pass_val, "MissingOciPassword");

    // A map with only the password has no username.
    var pass_only = std.StringHashMap([]const u8).init(aalloc);
    defer pass_only.deinit();
    try pass_only.put(push.password_key, "pass");
    const no_user = try system.add_port(.{ .secrets = pass_only });
    defer system.drop_port(no_user);

    const user_job = try spawnPush(&system, .{
        .url = "http://127.0.0.1:1/v2/",
        .repo = "library/test",
        .tags = @constCast(&[_][]const u8{"latest"}),
        .image = image,
        .secrets = no_user,
    });
    const user_res = try user_job.await();
    const user_val = switch (user_res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    _ = try expectFailure(&system, aalloc, user_val, "MissingOciUsername");

    // A raw .secret port is bytes with nowhere to carry a username: the op
    // requires the map.
    const raw = try system.add_port(.{ .secret = "pass" });
    defer system.drop_port(raw);
    const raw_job = try spawnPush(&system, .{
        .url = "http://127.0.0.1:1/v2/",
        .repo = "library/test",
        .tags = @constCast(&[_][]const u8{"latest"}),
        .image = image,
        .secrets = raw,
    });
    const raw_res = try raw_job.await();
    const raw_val = switch (raw_res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    _ = try expectFailure(&system, aalloc, raw_val, "InvalidSecretsPort");
}

test "push_oci_image surfaces API failures" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const aalloc = arena.allocator();

    var mock = try oci_mock.MockRegistry.init(alloc, io, "127.0.0.1");
    defer mock.deinit();
    mock.require_creds = true;
    try mock.start();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    const rw = system.store.rw();
    const image = try layoutSegment(io, aalloc, rw.wo());
    defer image.deinit(std.testing.allocator);
    const port = try credsPort(&system, aalloc, "test-user", "wrong-password");
    defer system.drop_port(port);

    const job = try spawnPush(&system, .{
        .url = mock.v2_base,
        .repo = "library/test",
        .tags = @constCast(&[_][]const u8{"latest"}),
        .image = image,
        .secrets = port,
    });
    const res = try job.await();
    const val = switch (res) {
        .ok => return error.UnexpectedSuccess,
        .err => |e| e,
    };
    const message = try expectFailure(&system, aalloc, val, "OciApi");
    try std.testing.expect(std.mem.indexOf(u8, message, "401") != null);
}
