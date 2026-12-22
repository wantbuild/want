//! secrets loads the named secrets supplied on a publish command line.
//!
//! `--secret NAME:PATH` reads a raw secret file into a `.secret` capability:
//! the file's bytes are the secret. `--secrets NAME:PATH` compiles a spore
//! module whose top-level exports are string map entries and interns it as a
//! `.secrets` capability, so several values (an API token, an account id, ...)
//! travel under one name. A PATH starting with `@` is not a host path: `.sp`
//! is appended to the rest and the result is looked up in the config's secret
//! directory (see Config.getSecret/getSecrets), so
//! `--secrets cloudflare:@map` loads the map kept at
//! $WANT_CONFIG_DIR/secret/map.sp. Both forms are matched against
//! the names a WANT's `.allow` grants declare; the build attaches the
//! resulting ports to the build and sink contexts of the matching planning
//! files.
//!
//! Secret values are compiled in an in-memory store, so they never reach the
//! persistent content store, and only port tokens (never the bytes) travel
//! through build tasks.
const std = @import("std");
const sys = @import("sys");
const spore = @import("spore");
const stores = @import("stores");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");
const config = @import("config.zig");

/// max_secret_file bounds the size of a secret file the loader reads. Secrets
/// are small; the bound keeps a mistaken path (a disk image, a log) from being
/// slurped into memory.
const max_secret_file = 4 << 20;

/// Spec is one parsed `--secret`/`--secrets` value: the name a WANT grant
/// refers to, the path to read, and whether the path is a spore map module
/// (`--secrets`) rather than raw bytes (`--secret`). A path may be prefixed
/// with `@`, which makes it a config secret: `.sp` is appended to the rest and
/// looked up in the config's secret directory (see load) rather than read as a
/// host path.
pub const Spec = struct {
    name: []const u8,
    path: []const u8,
    map: bool,
    /// config is true when the path was prefixed with `@`.
    config: bool = false,
};

/// parseSpec parses one `NAME:PATH` flag value. Name and path must both be
/// non-empty; the name is everything before the first ':' (so paths may
/// contain one). A path starting with `@` is a lookup in the config's secret
/// directory: the `@` is stripped and `.sp` is appended to form the file name.
pub fn parseSpec(value: []const u8, map: bool) !Spec {
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.SecretSpecMissingColon;
    const name = value[0..colon];
    var path = value[colon + 1 ..];
    if (name.len == 0) return error.SecretNameEmpty;
    const from_config = path.len > 0 and path[0] == '@';
    if (from_config) path = path[1..];
    if (path.len == 0) return error.SecretPathEmpty;
    return .{ .name = name, .path = path, .map = map, .config = from_config };
}

/// load interns the capability port for one spec. Every failure (an
/// unreadable file, a compile error, a non-string export) is reported before
/// the error is returned. On success the caller owns the returned port and
/// drops it with system.drop_port. The spec is borrowed from the caller.
/// `config_path` is the config directory an `@` spec is looked up in; it is
/// opened only when the spec asks for a config secret.
pub fn load(system: *sys.System, alloc: std.mem.Allocator, spec: Spec, config_path: []const u8) !sys.System.MycPort {
    var config_dir: ?std.Io.Dir = null;
    if (spec.config) {
        config_dir = std.Io.Dir.cwd().openDir(system.io, config_path, .{}) catch |err| {
            std.log.err("secrets: {s}: {s}", .{ spec.path, @errorName(err) });
            return error.SecretFileUnreadable;
        };
    }
    defer if (config_dir) |dir| dir.close(system.io);
    return if (spec.map) try loadMap(system, alloc, spec, config_dir) else try loadRaw(system, alloc, spec, config_dir);
}

// loadRaw interns the bytes of one raw secret as a `.secret` capability: the
// bytes are the secret. The bytes come from `spec.path` on the host, or from
// the config's secret directory when `spec.config` is set. The system keeps a
// copy; the read buffer is freed here.
fn loadRaw(system: *sys.System, alloc: std.mem.Allocator, spec: Spec, config_dir: ?std.Io.Dir) !sys.System.MycPort {
    const io = system.io;
    const bytes = if (spec.config)
        config.Config.init(config_dir orelse unreachable).getSecret(io, alloc, spec.path) catch |err| {
            std.log.err("secrets: {s}: {s}", .{ spec.path, @errorName(err) });
            return error.SecretFileUnreadable;
        }
    else
        std.Io.Dir.cwd().readFileAlloc(io, spec.path, alloc, .limited(max_secret_file)) catch |err| {
            std.log.err("secrets: {s}: {s}", .{ spec.path, @errorName(err) });
            return error.SecretFileUnreadable;
        };
    defer alloc.free(bytes);
    return system.add_port(.{ .secret = bytes });
}

// loadMap interns the exported name -> string map of one secret as a `.secrets`
// capability. The map is compiled from the spore package at `spec.path` (a host
// file, or the config secret of that name when `spec.config` is set). The
// compile runs against an in-memory store so the secret values stay out of the
// persistent content store; the system interns its own copy of the map before
// this returns.
fn loadMap(system: *sys.System, alloc: std.mem.Allocator, spec: Spec, config_dir: ?std.Io.Dir) !sys.System.MycPort {
    const io = system.io;

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const ns = if (spec.config) blk: {
        const secrets = config.Config.init(config_dir orelse unreachable);
        break :blk secrets.getSecrets(io, alloc, spec.path, mem.rw()) catch |err| {
            std.log.err("secrets: {s}: {s}", .{ spec.path, @errorName(err) });
            return error.SecretFileUnreadable;
        };
    } else blk: {
        const src = std.Io.Dir.cwd().readFileAlloc(io, spec.path, alloc, .limited(max_secret_file)) catch |err| {
            std.log.err("secrets: {s}: {s}", .{ spec.path, @errorName(err) });
            return error.SecretFileUnreadable;
        };
        defer alloc.free(src);

        // No sources: a secret map is self-contained (its values are
        // literals); the spore stdlib is appended by the session.
        var session = try spore.Session.init(alloc, &.{}, .{ .store = mem.rw() });
        defer session.deinit();

        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
        defer diags.deinit();
        const mod = session.buildScript(void, &diags, io, alloc, src) catch |err| switch (err) {
            error.CompileFailed => {
                const rendered = try renderDiags(alloc, spec.path, src, diags.items.items);
                defer alloc.free(rendered);
                std.log.err("secrets: {s}:\n{s}", .{ spec.path, rendered });
                return error.SecretsFileInvalid;
            },
            else => return err,
        };
        if (try mod.hasMain(io, alloc, session.ro())) {
            std.log.err("secrets: {s}: must export named secrets (`.NAME = \"value\"`), not end with an expression", .{spec.path});
            return error.SecretsFileInvalid;
        }
        break :blk mod.ns;
    };

    const entries = try myccanon.nsList(io, mem.ro(), alloc, ns);
    defer alloc.free(entries);

    // The caller-side map owns its keys and values; the defer frees whatever
    // was inserted, and the loop's errdefers release an entry that failed
    // before insertion.
    var map = std.StringHashMap([]const u8).init(alloc);
    defer {
        var it = map.iterator();
        while (it.next()) |e| {
            alloc.free(e.key_ptr.*);
            alloc.free(e.value_ptr.*);
        }
        map.deinit();
    }
    for (entries) |e| {
        const key = zigcelium.unmarshal([]u8, alloc, io, mem.ro(), e.key) catch |err| {
            std.log.err("secrets: {s}: unreadable export name: {s}", .{ spec.path, @errorName(err) });
            return error.SecretsFileInvalid;
        };
        errdefer alloc.free(key);
        const value = zigcelium.unwrapAnyValue([]u8, io, alloc, mem.ro(), e.value) catch |err| {
            std.log.err("secrets: {s}: export \"{s}\" is not a string: {s}", .{ spec.path, key, @errorName(err) });
            return error.SecretsFileInvalid;
        };
        errdefer alloc.free(value);
        try map.put(key, value);
    }
    return system.add_port(.{ .secrets = map });
}

// renderDiags renders compile diagnostics against the secret source they refer
// to, as `path:line:col: message` lines. The result is owned by alloc.
fn renderDiags(alloc: std.mem.Allocator, path: []const u8, src: []const u8, diags: []const spore.Diagnostic) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    var wrote = false;
    for (diags) |d| {
        if (wrote) try buf.writer.writeByte('\n');
        wrote = true;
        const pos = lineCol(src, d.beg);
        try buf.writer.print("{s}:{d}:{d}: {s}", .{ path, pos.line, pos.col, d.msg });
    }
    if (!wrote) try buf.writer.print("{s}: {s}", .{ path, @errorName(error.CompileFailed) });
    return buf.toOwnedSlice();
}

/// lineCol converts a byte offset into a 1-based line/column pair.
fn lineCol(src: []const u8, offset: u32) struct { line: usize, col: usize } {
    var line: usize = 1;
    var col: usize = 1;
    for (src, 0..) |c, i| {
        if (i >= offset) break;
        if (c == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        }
    }
    return .{ .line = line, .col = col };
}
