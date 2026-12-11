//! main is the GitHub release upload guest: a dnu usermode program the vm
//! executor boots as PID 1. It reads /request.json and the asset files from
//! the mounted filesystem, uploads them through the usermode HTTP device, and
//! writes /result.json to the writable upper the host captures.
//!
//! The host injects the API token from its granted HTTPClient capability, so
//! the guest only sends the per-request headers (accept, api version, content
//! type). The request's `base` is the session URL the host checks against the
//! client's allowed prefixes.

const std = @import("std");
const user = @import("dnu/user");
const posix = @import("dnu/svc").posix;
const github = @import("github.zig");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// Exit codes name the failing step so a failed run is diagnosable from the
/// job status alone.
const exit_no_boot: u8 = 0x10;
const exit_no_caps: u8 = 0x11;
const exit_sandbox: u8 = 0x12;
const exit_no_fs: u8 = 0x13;
const exit_no_http: u8 = 0x14;
const exit_read_request: u8 = 0x15;
const exit_bad_request: u8 = 0x17;
const exit_no_assets: u8 = 0x18;
const exit_read_asset: u8 = 0x19;
const exit_asset_too_large: u8 = 0x1a;
const exit_stringify: u8 = 0x1b;
const exit_write_result: u8 = 0x1c;
const exit_api: u8 = 0x20;

// /request is the caller's contract with this guest: one line each for the
// API base (the session URL), owner, repo, and tag, then one line per asset
// name to upload. The files live at /assets/<name> on the mounted tree. A
// line format rather than JSON keeps the spore side free of string escaping;
// none of these values contains a newline.

fn main(init: user.Init) !void {
    const boot_cfg = init.boot orelse user.exit(exit_no_boot);
    const caps = init.caps orelse user.exit(exit_no_caps);
    var sb: user.sandbox.Sandbox = undefined;
    sb.init(caps, init.io, boot_cfg.memory) catch user.exit(exit_sandbox);
    const dev = sb.httpClient() orelse user.exit(exit_no_http);

    // The sandbox pool is the only allocator; an arena releases the whole
    // run's requests and parsed JSON together when the process exits.
    var arena = std.heap.ArenaAllocator.init(sb.pool.allocator());
    defer arena.deinit();
    const alloc = arena.allocator();
    const vfs = sb.vfsClient() orelse user.exit(exit_no_fs);
    var fs_client = posix.Client.init(alloc, init.io, vfs) catch user.exit(exit_no_fs);
    const fs = &fs_client;

    const raw = readAll(fs, init.io, alloc, "/request") catch user.exit(exit_read_request);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    const base_url = lines.next() orelse user.exit(exit_bad_request);
    const owner = lines.next() orelse user.exit(exit_bad_request);
    const repo = lines.next() orelse user.exit(exit_bad_request);
    const tag = lines.next() orelse user.exit(exit_bad_request);
    if (owner.len == 0 or repo.len == 0 or tag.len == 0) user.exit(exit_bad_request);

    var assets = std.array_list.Managed([]const u8).init(alloc);
    while (lines.next()) |name| {
        if (name.len == 0) continue;
        assets.append(name) catch user.exit(exit_stringify);
    }
    if (assets.items.len == 0) user.exit(exit_no_assets);

    var client = github.Client.init(alloc, init.io, dev, base_url);
    const release = client.releaseByTag(owner, repo, tag) catch fail(fs, init.io, alloc, &client);

    var uploaded = std.array_list.Managed(github.Asset).init(alloc);
    for (assets.items) |name| {
        // An existing same-named asset is replaced: GitHub has no atomic
        // replace, so delete it before uploading.
        const existing = client.findAsset(owner, repo, release.id, name) catch fail(fs, init.io, alloc, &client);
        if (existing) |asset_id| {
            client.deleteAsset(owner, repo, asset_id) catch fail(fs, init.io, alloc, &client);
        }
        const path = std.fmt.allocPrint(alloc, "/assets/{s}", .{name}) catch user.exit(exit_read_asset);
        const data = readAll(fs, init.io, alloc, path) catch user.exit(exit_read_asset);
        if (data.len > github.max_asset_size) user.exit(exit_asset_too_large);
        const asset = client.uploadAsset(release, name, github.contentTypeFor(name), data) catch fail(fs, init.io, alloc, &client);
        uploaded.append(asset) catch user.exit(exit_stringify);
    }

    const result = github.ReleaseUpload{
        .owner = owner,
        .repo = repo,
        .tag = tag,
        .release_id = release.id,
        .assets = uploaded.items,
    };
    var out = std.Io.Writer.Allocating.init(alloc);
    std.json.Stringify.value(result, .{}, &out.writer) catch user.exit(exit_stringify);
    writeAll(fs, init.io, "/result.json", out.written()) catch user.exit(exit_write_result);
    return;
}

/// fail writes the API detail to /error.txt (best effort) and exits non-zero,
/// so the VM job fails and the message is in the captured output.
fn fail(fs: *posix.Client, io: std.Io, alloc: std.mem.Allocator, client: *github.Client) noreturn {
    const detail = client.detail orelse "GitHub API request failed";
    const msg = std.fmt.allocPrint(alloc, "{s}\n", .{detail}) catch detail;
    writeAll(fs, io, "/error.txt", msg) catch {};
    user.exit(exit_api);
}

/// readAll reads a whole file into `alloc`.
fn readAll(fs: *posix.Client, io: std.Io, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    const fd = fs.open(io, posix.at_fdcwd, path, posix.O.RDONLY);
    if (fd < 0) return error.OpenFailed;
    defer _ = fs.close(io, fd);

    var out = std.array_list.Managed(u8).init(alloc);
    errdefer out.deinit();
    while (true) {
        const n = fs.read(io, fd, 1 << 20);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(fs.bulkReply());
    }
    return out.toOwnedSlice();
}

/// writeAll creates/truncates `path` and writes `bytes` through the posix
/// client's staging buffer.
fn writeAll(fs: *posix.Client, io: std.Io, path: []const u8, bytes: []const u8) !void {
    const fd = fs.open(io, posix.at_fdcwd, path, posix.O.WRONLY | posix.O.CREAT | posix.O.TRUNC);
    if (fd < 0) return error.OpenFailed;
    defer _ = fs.close(io, fd);

    var off: usize = 0;
    while (off < bytes.len) {
        const chunk = @min(bytes.len - off, fs.bulkBuffer().len);
        @memcpy(fs.bulkBuffer()[0..chunk], bytes[off..][0..chunk]);
        const wrote = fs.writeBulk(io, fd, @intCast(chunk));
        if (wrote <= 0) return error.WriteFailed;
        off += @intCast(wrote);
    }
}

comptime {
    user.entrypointBoot(&main);
}
