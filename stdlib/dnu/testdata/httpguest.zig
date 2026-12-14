//! httpguest is the usermode HTTP-device smoke: it reads a base URL from
//! /url.txt on the read-only filesystem mount, performs one GET against the
//! `.http` device the host grants, and writes the response body to /out.txt on
//! the writable upper the host captures.
//!
//! It is a sandbox-root guest (PID 1), so it reads the host's scenario config
//! and wires its own fs and http services through `dnu/user.sandbox`. The
//! `.want` smoke boots it under vm.amd64_u with one fs mount and one http mount
//! and checks the captured output.

const std = @import("std");
const user = @import("dnu/user");
const posix = @import("dnu/svc").posix;

pub const std_options: std.Options = .{
    .page_size_min = 4096,
    .page_size_max = 4096,
};

/// Exit code for each failure, so a failed smoke says which step broke.
const exit_no_boot: u8 = 0x10;
const exit_no_caps: u8 = 0x11;
const exit_sandbox: u8 = 0x12;
const exit_no_fs: u8 = 0x13;
const exit_no_http: u8 = 0x14;
const exit_open_url: u8 = 0x15;
const exit_read_url: u8 = 0x16;
const exit_request: u8 = 0x17;
const exit_open_out: u8 = 0x18;
const exit_write_out: u8 = 0x19;

fn main(init: user.Init) !void {
    const boot_cfg = init.boot orelse user.exit(exit_no_boot);
    const caps = init.caps orelse user.exit(exit_no_caps);

    var sb: user.sandbox.Sandbox = undefined;
    sb.init(caps, init.io, boot_cfg) catch |err| switch (err) {
        error.BadConfig => user.exit(0x1a),
        error.NoIdentity => user.exit(0x1b),
        error.MissingRegion => user.exit(0x1c),
        error.MemMountFailed => user.exit(0x1d),
        error.FsQueue => user.exit(0x1e),
        error.FsPhys => user.exit(0x1f),
        error.FsBadReply => user.exit(0x20),
        error.FsFuseError => user.exit(0x21),
        error.FsQueueFull => user.exit(0x22),
        error.FsStart => user.exit(0x23),
        else => user.exit(exit_sandbox),
    };
    const vfs = sb.vfsClient() orelse user.exit(exit_no_fs);
    var fs_client = posix.Client.init(sb.pool.allocator(), init.io, vfs) catch user.exit(exit_no_fs);
    const fs = &fs_client;
    const http = sb.httpClient() orelse user.exit(exit_no_http);

    // /url.txt holds the base URL the granted HTTP capability allows.
    const fd = fs.open(init.io, posix.at_fdcwd, "/url.txt", posix.O.RDONLY);
    if (fd < 0) user.exit(exit_open_url);
    const n = fs.read(init.io, fd, 512);
    if (n < 0) user.exit(exit_read_url);
    const url = fs.bulkReply();
    _ = fs.close(init.io, fd);

    const resp = http.do(init.io, .{
        .method = .GET,
        .url = url,
        .path = "/data",
    }) catch user.exit(exit_request);

    const out = fs.open(init.io, posix.at_fdcwd, "/out.txt", posix.O.WRONLY | posix.O.CREAT | posix.O.TRUNC);
    if (out < 0) user.exit(exit_open_out);
    var off: usize = 0;
    while (off < resp.body.len) {
        const chunk = @min(resp.body.len - off, fs.bulkBuffer().len);
        @memcpy(fs.bulkBuffer()[0..chunk], resp.body[off..][0..chunk]);
        const wrote = fs.writeBulk(init.io, out, @intCast(chunk));
        if (wrote <= 0) user.exit(exit_write_out);
        off += @intCast(wrote);
    }
    _ = fs.close(init.io, out);
    return;
}

comptime {
    user.entrypointBoot(&main);
}
