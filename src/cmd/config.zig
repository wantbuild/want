const std = @import("std");
const stores = @import("stores");
const spore = @import("spore");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");

/// The environment variable that can be used to override the config path.
/// When this is empty
pub const ENV_CONFIG_DIR = "WANT_CONFIG_DIR";
pub const ENV_STATE_DIR = "WANT_STATE_DIR";

/// resolveConfigPath returns the config directory path: the WANT_CONFIG_DIR
/// environment variable when set, otherwise $HOME/.config/want. The returned
/// slice points into `buf` for the default case.
pub fn resolveConfigPath(environ_map: anytype, buf: []u8) ![]const u8 {
    if (environ_map.get(ENV_CONFIG_DIR)) |p| return p;
    const home = environ_map.get("HOME") orelse "/tmp";
    return std.fmt.bufPrint(buf, "{s}/.config/want", .{home});
}

/// resolveStatePath returns the state directory path: the WANT_STATE_DIR
/// environment variable when set, otherwise $HOME/.want. The returned slice
/// points into `buf` for the default case.
pub fn resolveStatePath(environ_map: anytype, buf: []u8) ![]const u8 {
    if (environ_map.get(ENV_STATE_DIR)) |p| return p;
    const home = environ_map.get("HOME") orelse "/tmp";
    return std.fmt.bufPrint(buf, "{s}/.want", .{home});
}

/// printConfig implements `want config`: it reports the resolved state and
/// config directories, then compiles the config directory as a spore module
/// (see Config.loadModule) and prints the module's exported names, one per
/// line. A missing config directory is an empty module; a module that fails
/// to compile has already been reported by loadModule.
pub fn printConfig(io: std.Io, alloc: std.mem.Allocator, state_path: []const u8, config_path: []const u8) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;
    try stdout_writer.print(ENV_STATE_DIR ++ " = {s}\n", .{state_path});
    try stdout_writer.print(ENV_CONFIG_DIR ++ " = {s}\n", .{config_path});

    var config_dir = std.Io.Dir.cwd().openDir(io, config_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try stdout_writer.flush();
            return;
        },
        else => return err,
    };
    defer config_dir.close(io);

    // The config module is only read, so compile it into a scratch store that
    // lives for this command.
    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const config = Config.init(config_dir);
    defer config.deinit();

    // print module exports
    try stdout_writer.print("CONFIG:\n", .{});
    const ns = try config.loadModule(io, alloc, mem.rw());
    const entries = try myccanon.nsList(io, mem.ro(), alloc, ns);
    defer alloc.free(entries);
    for (entries) |entry| {
        const name = try zigcelium.unmarshal([]u8, alloc, io, mem.ro(), entry.key);
        defer alloc.free(name);
        try stdout_writer.print("  {s}\n", .{name});
    }

    // print secrets
    var secrets: std.ArrayList([]const u8) = .empty;
    defer {
        for (secrets.items) |name| alloc.free(name);
        secrets.deinit(alloc);
    }
    try stdout_writer.print("SECRETS:\n", .{});
    try config.listSecrets(io, alloc, &secrets);
    for (secrets.items) |name| try stdout_writer.print("  {s}\n", .{name});
    try stdout_writer.flush();
}

/// Config is the in-memory representation of the Want config directory.
pub const Config = struct {
    dir: std.Io.Dir,

    pub fn init(config_dir: std.Io.Dir) Config {
        return .{
            .dir = config_dir,
        };
    }

    pub fn deinit(_: Config) void {
        // TODO: config will eventually watch the files in the background.
    }

    /// loadModule compiles the whole config directory as one spore module:
    /// its immediate `.sp` files are the unnamed root package, and its
    /// subdirectories are packages importable by path. The compiled module
    /// lives in `store`; the returned namespace references it, so the store
    /// must outlive the namespace. A compilation that produced diagnostics is
    /// reported to the log and fails with error.CompileFailed.
    pub fn loadModule(self: Config, io: std.Io, alloc: std.mem.Allocator, store: stores.RW) !myccanon.NS {
        var src = spore.DirSource.init(self.dir, dirFilter);
        const srcs = [_]spore.Source{src.source()};
        var session = try spore.Session.init(alloc, &srcs, .{ .store = store });
        defer session.deinit();

        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
        defer diags.deinit();

        const mod = session.build(io, "", &diags) catch |err| {
            if (diags.count() > 0) reportDiags(io, alloc, self.dir, &diags);
            return err;
        };
        return mod.ns;
    }

    fn dirFilter(p: []const u8) bool {
        return !std.mem.startsWith(u8, p, "secret/");
    }

    pub fn secretsDir(self: Config, io: std.Io) !std.Io.Dir {
        const secret_subpath = "secret";
        return self.dir.openDir(io, secret_subpath, .{ .iterate = true });
    }

    /// listSecrets appends the names of each secret to out; every name is
    /// allocated with `a`. A config with no secret directory has no secrets.
    pub fn listSecrets(self: Config, io: std.Io, a: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
        const dir = self.secretsDir(io) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer dir.close(io);
        var it = dir.iterate();
        const init_len = out.items.len;
        while (try it.next(io)) |ent| {
            const name = if (std.mem.endsWith(u8, ent.name, ".sp"))
                try a.dupe(u8, ent.name[0 .. ent.name.len - 3])
            else
                try a.dupe(u8, ent.name);
            errdefer a.free(name);
            try out.append(a, name);
        }
        const final_len = out.items.len;
        std.sort.block([]const u8, out.items[init_len..final_len], {}, lessThanName);
    }
};

/// lessThanName orders secret names lexicographically.
fn lessThanName(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// reportDiags logs a failed config compile's diagnostics, prefixed with the
/// config directory's path.
fn reportDiags(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir, diags: *const spore.Diagnostics) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = std.Io.Dir.realPath(dir, io, &path_buf) catch null;
    const path: []const u8 = if (path_len) |n| path_buf[0..n] else "config";
    const rendered = diags.render(alloc) catch return;
    defer alloc.free(rendered);
    std.log.err("config: {s}: module failed to compile:\n{s}", .{ path, rendered });
}

test "loadModule compiles the whole config directory as one spore module" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "settings.sp", .data =
        \\.WANT_LOG_LEVEL = "info"
        \\
    });
    // Non-spore files in the directory are invisible to the module.
    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "not part of the module\n" });

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const config = Config.init(tmp.dir);
    const ns = try config.loadModule(io, alloc, mem.rw());

    const value = try myccanon.nsGet(io, alloc, mem.ro(), ns, "WANT_LOG_LEVEL");
    try std.testing.expect(value != null);
    const text = try zigcelium.unwrapAnyValue([]u8, io, alloc, mem.ro(), value.?);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("info", text);
}

test "loadModule compiles an empty config directory to an empty module" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const config = Config.init(tmp.dir);
    const ns = try config.loadModule(io, alloc, mem.rw());
    const entries = try myccanon.nsList(io, mem.ro(), alloc, ns);
    defer alloc.free(entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

test "listSecrets lists the names in the secret directory" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "secret");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret/cloudflare", .data = "token\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret/github", .data = "token\n" });

    const config = Config.init(tmp.dir);
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    try config.listSecrets(io, alloc, &names);

    // The appended names come back sorted.
    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    try std.testing.expectEqualStrings("cloudflare", names.items[0]);
    try std.testing.expectEqualStrings("github", names.items[1]);
}

test "listSecrets is empty without a secret directory" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const config = Config.init(tmp.dir);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    try config.listSecrets(io, alloc, &names);
    try std.testing.expectEqual(@as(usize, 0), names.items.len);
}
