//! http loads the named HTTP clients supplied on a publish command line.
//!
//! `--http NAME:PATH` compiles the client spec at `PATH` and pairs it with
//! `NAME`, matching the names a WANT's `.allow` grants declare. The spec is a
//! spore script that imports `want:net/http` and ends with a `ClientSpec` value,
//! so the loader compiles it and gets exactly the structure it needs to build
//! the client:
//!
//!   http = (#import "want:net/http")
//!   (http.ClientSpec {
//!       .allowed_prefixes = ["https://api.github.com/"]
//!       .headers = [{.key = "Accept" .value = "application/json"} {.key = "authorization" .value = "Bearer <token>"}]
//!   })
//!
//! A PATH starting with `@` is not a host path: `.sp` is appended to the rest
//! and the result is looked up in the config's http directory (see
//! Config.getHttpSession), so `--http github:@github` compiles the spec kept at
//! $WANT_CONFIG_DIR/http/github.sp. This mirrors the secret loader's `@` form
//! (see cmd/secrets.zig).
//!
//! Only the spec's prefixes and headers travel through build tasks; they are
//! plain strings, so they are copied into the (never cached) publish build's
//! task and on into each sink that receives the grant.

const std = @import("std");
const sys = @import("sys");
const exec = @import("exec");
const spore = @import("spore");
const stores = @import("stores");
const want = @import("want");
const config = @import("config.zig");

/// max_http_spec bounds the size of a client spec file the loader reads.
/// A spec is small; the bound keeps a mistaken path from being slurped.
const max_http_spec = 64 << 10;

/// Spec is one parsed `--http` value: the name a WANT grant refers to and the
/// path to the client spec. A path prefixed with `@` names a `.sp` file in the
/// config's http directory (see load) rather than a host path.
pub const Spec = struct {
    name: []const u8,
    path: []const u8,
    /// config is true when the path was prefixed with `@`.
    config: bool = false,
};

/// parseSpec parses one `NAME:PATH` flag value. Name and path must both be
/// non-empty; the name is everything before the first ':' (so paths may
/// contain one). A path starting with `@` is a lookup in the config's http
/// directory: the `@` is stripped and `.sp` is appended to form the file name.
pub fn parseSpec(value: []const u8) !Spec {
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.HttpSpecMissingColon;
    const name = value[0..colon];
    var path = value[colon + 1 ..];
    if (name.len == 0) return error.HttpNameEmpty;
    const from_config = path.len > 0 and path[0] == '@';
    if (from_config) path = path[1..];
    if (path.len == 0) return error.HttpPathEmpty;
    return .{ .name = name, .path = path, .config = from_config };
}

/// load compiles one ClientSpec for one spec. Every failure (an unreadable
/// file, a compile error, an invalid prefix) is reported before the error is
/// returned; on success the caller frees the spec with unload. The spec is
/// borrowed from the caller. `config_path` is the config directory an `@`
/// spec is looked up in; it is opened only when the spec needs it.
pub fn load(system: *sys.System, alloc: std.mem.Allocator, spec: Spec, config_path: []const u8) !sys.http.ClientSpec {
    var config_dir: ?std.Io.Dir = null;
    if (spec.config) {
        config_dir = std.Io.Dir.cwd().openDir(system.io, config_path, .{}) catch |err| {
            std.log.err("http: {s}: {s}", .{ spec.path, @errorName(err) });
            return error.HttpFileUnreadable;
        };
    }
    defer if (config_dir) |dir| dir.close(system.io);
    const src = if (spec.config)
        config.Config.init(config_dir orelse unreachable).getHttpSession(system.io, alloc, spec.path) catch |err| {
            std.log.err("http: {s}: {s}", .{ spec.path, @errorName(err) });
            return error.HttpFileUnreadable;
        }
    else
        std.Io.Dir.cwd().readFileAlloc(system.io, spec.path, alloc, .limited(max_http_spec)) catch |err| {
            std.log.err("http: {s}: {s}", .{ spec.path, @errorName(err) });
            return error.HttpFileUnreadable;
        };
    defer alloc.free(src);

    return try compileSpec(system, alloc, src, spec.path);
}

/// compileSpec compiles one client spec script against the embedded want
/// stdlib and evaluates its unbound value as a `sys.http.ClientSpec`. The
/// returned prefixes and headers are allocated from `alloc`. A compile error,
/// a missing value, or a malformed prefix is reported to the log and fails
/// with error.HttpSpecInvalid.
fn compileSpec(system: *sys.System, alloc: std.mem.Allocator, src: []const u8, path: []const u8) !sys.http.ClientSpec {
    const io = system.io;

    // The spec is self-contained apart from its `want:net/http` import, so it
    // compiles in an in-memory store and never reaches the content store.
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    var session = try spore.Session.init(alloc, &.{want.STDLIB_SOURCE()}, .{ .store = mem.rw() });
    defer session.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
    defer diags.deinit();

    const pkg = session.buildScript(sys.http.ClientSpec, &diags, io, alloc, src) catch {
        if (diags.count() > 0) reportDiags(alloc, path, &diags);
        return error.HttpSpecInvalid;
    };
    const spec = spore.packageMain(sys.http.ClientSpec, &diags, io, alloc, alloc, mem.ro(), mem.wo(), pkg) catch {
        if (diags.count() > 0) reportDiags(alloc, path, &diags);
        return error.HttpSpecInvalid;
    };

    if (spec.allowed_prefixes.len == 0) {
        std.log.err("http: {s}: client spec allowed_prefixes is empty", .{path});
        return error.HttpSpecInvalid;
    }
    for (spec.allowed_prefixes) |prefix| {
        if (prefix.len == 0) {
            std.log.err("http: {s}: allowed prefix is empty", .{path});
            return error.HttpSpecInvalid;
        }
        const uri = std.Uri.parse(prefix) catch {
            std.log.err("http: {s}: allowed prefix is not a URL: {s}", .{ path, prefix });
            return error.HttpSpecInvalid;
        };
        if (!isHttpScheme(uri.scheme) or uri.host == null) {
            std.log.err("http: {s}: allowed prefix must be http(s) with a host: {s}", .{ path, prefix });
            return error.HttpSpecInvalid;
        }
    }
    return spec;
}

/// unload frees the heap parts of one ClientSpec load returned.
pub fn unload(alloc: std.mem.Allocator, spec: sys.http.ClientSpec) void {
    deinitSpec(alloc, spec);
}

/// deinitSpec frees the heap parts of a loaded ClientSpec: each allowed
/// prefix and the prefix list, each header's key and value, and each
/// credential's key, header, and prefix (and their lists).
fn deinitSpec(alloc: std.mem.Allocator, spec: sys.http.ClientSpec) void {
    for (spec.allowed_prefixes) |prefix| alloc.free(prefix);
    alloc.free(spec.allowed_prefixes);
    for (spec.headers) |h| {
        alloc.free(h.key);
        alloc.free(h.value);
    }
    alloc.free(spec.headers);
    for (spec.parameters) |p| {
        alloc.free(p[0]);
        alloc.free(p[1]);
    }
    alloc.free(spec.parameters);
}

/// reportDiags renders a failed spec compile's diagnostics through the spore
/// renderer without emitting source text (a spec may contain credentials).
fn reportDiags(alloc: std.mem.Allocator, path: []const u8, diags: *const spore.Diagnostics) void {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    diags.renderTo(&buf.writer, .{ .include_source = false, .fallback_file = path }) catch return;
    std.log.err("http: {s}: client spec failed to compile:\n{s}", .{ path, buf.written() });
}

/// isHttpScheme reports whether scheme is http or https.
fn isHttpScheme(scheme: []const u8) bool {
    return std.mem.eql(u8, scheme, "http") or std.mem.eql(u8, scheme, "https");
}

test "parseSpec reads NAME:PATH with an optional @ config prefix" {
    const host = try parseSpec("github:https://api.github.com");
    try std.testing.expectEqualStrings("github", host.name);
    try std.testing.expectEqualStrings("https://api.github.com", host.path);
    try std.testing.expect(!host.config);

    // A URL path may itself contain ':', so only the first one splits.
    const port = try parseSpec("local:http://127.0.0.1:8080");
    try std.testing.expectEqualStrings("local", port.name);
    try std.testing.expectEqualStrings("http://127.0.0.1:8080", port.path);
    try std.testing.expect(!port.config);

    const cfg = try parseSpec("github:@github");
    try std.testing.expectEqualStrings("github", cfg.name);
    try std.testing.expectEqualStrings("github", cfg.path);
    try std.testing.expect(cfg.config);

    try std.testing.expectError(error.HttpSpecMissingColon, parseSpec("github"));
    try std.testing.expectError(error.HttpNameEmpty, parseSpec(":github"));
    try std.testing.expectError(error.HttpPathEmpty, parseSpec("github:"));
    try std.testing.expectError(error.HttpPathEmpty, parseSpec("github:@"));
}

test "load appends .sp to @ config spec names" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var cfg = std.testing.tmpDir(.{ .iterate = true });
    defer cfg.cleanup();
    try cfg.dir.createDirPath(io, "http");
    try cfg.dir.writeFile(io, .{ .sub_path = "http/api.sp", .data =
        \\http = (#import "want:net/http")
        \\(http.ClientSpec {
        \\  .allowed_prefixes = ["https://api.github.com/"]
        \\  .headers = []
        \\  .parameters = []
        \\})
        \\
    });
    var config_buf: [std.fs.max_path_bytes]u8 = undefined;
    const config_path = config_buf[0..try std.Io.Dir.realPath(cfg.dir, io, &config_buf)];

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTestWith(alloc, tmp.dir, try exec.Executor.create(sys.testIo(), alloc), .{ .budget = try sys.hostCost() });
    defer system.deinit();

    const spec = Spec{ .name = "api", .path = "api", .config = true };
    const loaded = try load(&system, alloc, spec, config_path);
    defer unload(alloc, loaded);
    try std.testing.expectEqual(@as(usize, 1), loaded.allowed_prefixes.len);
    try std.testing.expectEqualStrings("https://api.github.com/", loaded.allowed_prefixes[0]);
}

test "compileSpec compiles a want:net/http ClientSpec script" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var system = try sys.System.initTestWith(alloc, tmp.dir, try exec.Executor.create(sys.testIo(), alloc), .{ .budget = try sys.hostCost() });
    defer system.deinit();

    // The spec imports want:net/http and ends in a ClientSpec value; the loader
    // evaluates it and gets the allowed prefixes and headers it needs.
    const src =
        \\http = (#import "want:net/http")
        \\(http.ClientSpec {
        \\  .allowed_prefixes = ["https://api.github.com/"]
        \\  .headers = [{.key = "Accept" .value = "application/json"} {.key = "authorization" .value = "Bearer test-token"}]
        \\  .parameters = []
        \\})
        \\
    ;
    const spec = try compileSpec(&system, alloc, src, "test.sp");
    defer deinitSpec(alloc, spec);
    try std.testing.expectEqual(@as(usize, 1), spec.allowed_prefixes.len);
    try std.testing.expectEqualStrings("https://api.github.com/", spec.allowed_prefixes[0]);
    try std.testing.expectEqual(@as(usize, 2), spec.headers.len);
    try std.testing.expectEqualStrings("Accept", spec.headers[0].key);
    try std.testing.expectEqualStrings("application/json", spec.headers[0].value);
    try std.testing.expectEqualStrings("authorization", spec.headers[1].key);
    try std.testing.expectEqualStrings("Bearer test-token", spec.headers[1].value);
}
