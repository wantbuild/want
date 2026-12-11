//! main is the Cloudflare Pages deploy guest: a dnu usermode program the vm
//! executor boots as PID 1. It reads /request and walks /assets on the mounted
//! filesystem, uploads through the usermode HTTP device, and writes
//! /result.json to the writable upper the host captures.
//!
//! The host injects the account API token from its granted HTTPClient
//! capability; the guest fetches the short-lived upload JWT and sends it as its
//! own authorization header.

const std = @import("std");
const user = @import("dnu/user");
const posix = @import("dnu/svc").posix;
const cloudflare = @import("cloudflare.zig");

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

const exit_no_boot: u8 = 0x10;
const exit_no_caps: u8 = 0x11;
const exit_sandbox: u8 = 0x12;
const exit_no_fs: u8 = 0x13;
const exit_no_http: u8 = 0x14;
const exit_read_request: u8 = 0x15;
const exit_bad_request: u8 = 0x16;
const exit_walk: u8 = 0x17;
const exit_no_assets: u8 = 0x18;
const exit_too_many: u8 = 0x19;
const exit_stringify: u8 = 0x1a;
const exit_write_result: u8 = 0x1b;
const exit_api: u8 = 0x20;

// /request is the caller's contract with this guest: one line each for the API
// base (the session URL), the project, the branch, and the commit message. An
// empty branch deploys to the project's production branch. The asset tree is
// walked from /assets; a line format keeps the spore side free of JSON escaping.

fn main(init: user.Init) !void {
    const boot_cfg = init.boot orelse user.exit(exit_no_boot);
    const caps = init.caps orelse user.exit(exit_no_caps);
    var sb: user.sandbox.Sandbox = undefined;
    sb.init(caps, init.io, boot_cfg.memory) catch user.exit(exit_sandbox);
    const dev = sb.httpClient() orelse user.exit(exit_no_http);

    var arena = std.heap.ArenaAllocator.init(sb.pool.allocator());
    defer arena.deinit();
    const alloc = arena.allocator();
    const vfs = sb.vfsClient() orelse user.exit(exit_no_fs);
    var fs_client = posix.Client.init(alloc, init.io, vfs) catch user.exit(exit_no_fs);
    const fs = &fs_client;

    const raw = readAll(fs, init.io, alloc, "/request") catch user.exit(exit_read_request);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    const base_url = lines.next() orelse user.exit(exit_bad_request);
    const project = lines.next() orelse user.exit(exit_bad_request);
    const branch = lines.next() orelse user.exit(exit_bad_request);
    const message = lines.next() orelse user.exit(exit_bad_request);
    if (project.len == 0) user.exit(exit_bad_request);
    // The account id never enters the guest: the host resolves this
    // placeholder from the HTTP client's granted vars before the request.
    const account = "{CLOUDFLARE_ACCOUNT_ID}";

    var client = cloudflare.Client.init(alloc, init.io, dev, base_url);

    var assets = std.array_list.Managed(cloudflare.Asset).init(alloc);
    walkAssets(fs, init.io, alloc, &client, "/assets", "", &assets) catch |err| switch (err) {
        error.UnsupportedPagesFile => user.exit(exit_walk),
        else => user.exit(exit_walk),
    };
    if (assets.items.len == 0) user.exit(exit_no_assets);
    if (assets.items.len > cloudflare.max_file_count) user.exit(exit_too_many);
    std.mem.sort(cloudflare.Asset, assets.items, {}, cloudflare.assetLess);

    const manifest = client.manifestJson(assets.items) catch user.exit(exit_stringify);
    const jwt = client.uploadToken(account, project) catch fail(fs, init.io, alloc, &client);
    const missing = client.checkMissing(jwt, assets.items) catch fail(fs, init.io, alloc, &client);
    uploadMissing(fs, init.io, alloc, &client, assets.items, missing, jwt) catch |err| switch (err) {
        error.CloudflareApi => fail(fs, init.io, alloc, &client),
        else => user.exit(exit_walk),
    };
    // Best effort: a failure only costs re-uploads next time.
    client.upsertHashes(jwt, assets.items) catch {};
    const deployment = client.createDeployment(account, project, manifest, branch, message) catch fail(fs, init.io, alloc, &client);

    var out = std.Io.Writer.Allocating.init(alloc);
    std.json.Stringify.value(deployment, .{}, &out.writer) catch user.exit(exit_stringify);
    writeAll(fs, init.io, "/result.json", out.written()) catch user.exit(exit_write_result);
    return;
}

fn fail(fs: *posix.Client, io: std.Io, alloc: std.mem.Allocator, client: *cloudflare.Client) noreturn {
    const detail = client.detail orelse "Cloudflare API request failed";
    const msg = std.fmt.allocPrint(alloc, "{s}\n", .{detail}) catch detail;
    writeAll(fs, io, "/error.txt", msg) catch {};
    user.exit(exit_api);
}

/// walkAssets recursively lists `dir` (whose paths are relative to the asset
/// root as `rel`) and appends one Asset per regular file.
fn walkAssets(
    fs: *posix.Client,
    io: std.Io,
    alloc: std.mem.Allocator,
    client: *cloudflare.Client,
    dir: []const u8,
    rel: []const u8,
    assets: *std.array_list.Managed(cloudflare.Asset),
) !void {
    const fd = fs.open(io, posix.at_fdcwd, dir, posix.O.RDONLY);
    if (fd < 0) return error.OpenFailed;
    defer _ = fs.close(io, fd);

    while (true) {
        const n = fs.getdents(io, fd, 1 << 20);
        if (n < 0) return error.ReaddirFailed;
        if (n == 0) break;
        const buf = fs.bulkReply();
        var off: usize = 0;
        while (off + 19 <= buf.len) {
            const reclen = std.mem.readInt(u16, buf[off + 16 ..][0..2], .little);
            if (reclen < 19 or off + reclen > buf.len) break;
            const dtype = buf[off + 18];
            const name_field = buf[off + 19 ..][0..(reclen - 19)];
            const name_end = std.mem.indexOfScalar(u8, name_field, 0) orelse name_field.len;
            const name = name_field[0..name_end];
            off += reclen;
            if (name.len == 0) continue;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

            const full = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
            const child_rel = if (rel.len == 0)
                try alloc.dupe(u8, name)
            else
                try std.fmt.allocPrint(alloc, "{s}/{s}", .{ rel, name });
            if (dtype == 4) {
                try walkAssets(fs, io, alloc, client, full, child_rel, assets);
                continue;
            }
            try addAsset(fs, io, alloc, client, full, child_rel, assets);
        }
    }
}

fn addAsset(
    fs: *posix.Client,
    io: std.Io,
    alloc: std.mem.Allocator,
    client: *cloudflare.Client,
    full: []const u8,
    rel: []const u8,
    assets: *std.array_list.Managed(cloudflare.Asset),
) !void {
    if (cloudflare.isPagesFunctionFile(rel)) return error.UnsupportedPagesFile;
    const data = try readAll(fs, io, alloc, full);
    if (data.len > cloudflare.max_file_size) return error.FileTooLarge;
    try assets.append(.{
        .path = rel,
        .hash = try client.hashAsset(data, rel),
        .size = data.len,
        .content_type = cloudflare.contentTypeFor(rel),
    });
}

fn uploadMissing(
    fs: *posix.Client,
    io: std.Io,
    alloc: std.mem.Allocator,
    client: *cloudflare.Client,
    assets: []const cloudflare.Asset,
    missing: []const bool,
    jwt: []const u8,
) !void {
    var ups = std.array_list.Managed(cloudflare.Upload).init(alloc);
    var size: usize = 0;
    for (assets, 0..) |*a, i| {
        if (!missing[i]) continue;
        if (ups.items.len > 0 and (size + a.size > cloudflare.max_bucket_size or ups.items.len >= cloudflare.max_bucket_files)) {
            try client.uploadAssets(jwt, ups.items);
            ups.clearRetainingCapacity();
            size = 0;
        }
        const full = try std.fmt.allocPrint(alloc, "/assets/{s}", .{a.path});
        const data = try readAll(fs, io, alloc, full);
        try ups.append(.{ .hash = a.hash[0..], .content_type = a.content_type, .data = data });
        size += a.size;
    }
    if (ups.items.len > 0) try client.uploadAssets(jwt, ups.items);
}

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
