const std = @import("std");
const stores = @import("stores");
const spore = @import("spore");
const sys = @import("sys");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");
const exec = @import("exec");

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

/// root_num/root_den is the share of each host resource a root job may use
/// when the config sets no `.budget`. Memory and CPU both derive from this one
/// rule, so changing it moves both. The rule lives here, not in sys: sys only
/// reports the host's full capacity (sys.hostCost), and the CLI decides how
/// much of it a build may use.
const root_num: u64 = 3;
const root_den: u64 = 4;

/// rootShare returns root_num/root_den of `total`.
fn rootShare(total: u64) u64 {
    return total / root_den * root_num;
}

/// defaultBudget returns the fallback root-job ceiling: about 75% of the host's
/// total memory and CPU, so a root build may use most of the machine without
/// exhausting it.
pub fn defaultBudget() !sys.Cost {
    const host = try sys.hostCost();
    return .{
        .memory = rootShare(host.memory),
        .cpu = rootShare(host.cpu),
    };
}

/// resolveBudget resolves the root-job ceiling from the config directory at
/// `config_path`: its `.budget` export when present, otherwise the 75%
/// default. A missing directory (no WANT_CONFIG_DIR and no
/// $HOME/.config/want) yields the default. The config module is compiled into
/// a scratch store local to this call.
pub fn resolveBudget(io: std.Io, alloc: std.mem.Allocator, config_path: []const u8) !sys.Cost {
    var config_dir = std.Io.Dir.cwd().openDir(io, config_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return defaultBudget(),
        else => return err,
    };
    defer config_dir.close(io);

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const config = Config.init(config_dir);
    defer config.deinit();
    return config.budget(io, alloc, mem.rw());
}

/// printConfig implements `want config`: it reports the resolved state and
/// config directories and the vm executor's crosvm override, then compiles
/// the config directory as a spore package (see Config.loadPackage) and prints
/// the package's exported names, one per line, followed by the config's secret
/// names and HTTP client names. A missing config directory is an empty
/// package; a package that fails to compile has already been reported by
/// loadPackage.
pub fn printConfig(io: std.Io, alloc: std.mem.Allocator, environ_map: anytype, state_path: []const u8, config_path: []const u8) !void {
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    const stdout_writer = &stdout_file_writer.interface;
    try stdout_writer.print(ENV_STATE_DIR ++ " = {s}\n", .{state_path});
    try stdout_writer.print(ENV_CONFIG_DIR ++ " = {s}\n", .{config_path});
    // The vm executor runs the guest arch's qemu-system-* from this directory
    // when it is set, and from PATH otherwise.
    try stdout_writer.print(exec.vm.ENV_QEMU ++ " = {s}\n", .{
        environ_map.get(exec.vm.ENV_QEMU) orelse "(unset; vm.<arch> runs the guest arch's qemu-system-* from PATH)",
    });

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
    const ns = try config.loadPackage(io, alloc, mem.rw());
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

    // print http clients
    var http_clients: std.ArrayList([]const u8) = .empty;
    defer {
        for (http_clients.items) |name| alloc.free(name);
        http_clients.deinit(alloc);
    }
    try stdout_writer.print("HTTP:\n", .{});
    try config.listHttpSessions(io, alloc, &http_clients);
    for (http_clients.items) |name| try stdout_writer.print("  {s}\n", .{name});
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

    /// loadPackage compiles the whole config directory as one spore package:
    /// its immediate `.sp` files are the unnamed root package, and its
    /// subdirectories are packages importable by path. The compiled package
    /// lives in `store`; the returned namespace references it, so the store
    /// must outlive the namespace. A compilation that produced diagnostics is
    /// reported to the log and fails with error.CompileFailed.
    pub fn loadPackage(self: Config, io: std.Io, alloc: std.mem.Allocator, store: stores.RW) !myccanon.NS {
        var src = spore.DirSource.init(self.dir, dirFilter);
        const srcs = [_]spore.Source{src.source()};
        var session = try spore.Session.init(alloc, &srcs, .{ .store = store });
        defer session.deinit();

        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(alloc));
        defer diags.deinit();

        const pkg = session.build(io, "", &diags) catch |err| {
            if (diags.count() > 0) reportDiags(io, alloc, self.dir, &diags);
            return err;
        };
        return pkg.ns;
    }

    fn dirFilter(p: []const u8) bool {
        // Secret values and HTTP session specs are read individually (never
        // compiled into the config package), so neither subdirectory is part
        // of the package.
        return !std.mem.startsWith(u8, p, "secret/") and
            !std.mem.startsWith(u8, p, "http/");
    }

    /// budget resolves the root-job ceiling: the module's `.budget` export when
    /// present, otherwise the 75% default (defaultBudget). The config module is
    /// compiled into `store`; the returned Cost is a plain value, so the store
    /// only has to outlive the call.
    pub fn budget(self: Config, io: std.Io, alloc: std.mem.Allocator, store: stores.RW) !sys.Cost {
        const ns = try self.loadPackage(io, alloc, store);
        const value = try myccanon.nsGet(io, alloc, store.ro(), ns, "budget");
        if (value) |v| return zigcelium.unwrapAnyValue(sys.Cost, io, alloc, store.ro(), v);
        return defaultBudget();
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

    /// getSecret allocates and returns the secret at name if it exists. The
    /// file is `name.sp` in the secret directory (see readConfigFile).
    pub fn getSecret(self: Config, io: std.Io, a: std.mem.Allocator, name: []const u8) ![]const u8 {
        const sdir = try self.secretsDir(io);
        defer sdir.close(io);
        return readConfigFile(sdir, io, a, name);
    }

    pub fn httpDir(self: Config, io: std.Io) !std.Io.Dir {
        const http_subpath = "http";
        return self.dir.openDir(io, http_subpath, .{ .iterate = true });
    }

    /// listHttpSessions appends the names of each HTTP session spec to out;
    /// every name is allocated with `a`. A config with no http directory has
    /// no sessions. Like listSecrets, a `.sp` suffix is stripped: the reported
    /// name is what `@name` looks up as `http/name.sp`.
    pub fn listHttpSessions(self: Config, io: std.Io, a: std.mem.Allocator, out: *std.ArrayList([]const u8)) !void {
        const dir = self.httpDir(io) catch |err| switch (err) {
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

    /// getHttpSession reads the HTTP session spec source at `name` in the
    /// config's http directory. The spec is a spore script ending in a
    /// `want:net/http.ClientSpec` value; the http loader compiles and evaluates
    /// it (see cmd/http.zig). The file is `name.sp` (see readConfigFile).
    pub fn getHttpSession(self: Config, io: std.Io, a: std.mem.Allocator, name: []const u8) ![]const u8 {
        const hdir = try self.httpDir(io);
        defer hdir.close(io);
        return readConfigFile(hdir, io, a, name);
    }

    /// getSecrets compiles the file at `name.sp` in the secret directory as a
    /// spore package and returns its exported named values as a namespace. The
    /// compiled namespace lives in `store`, which must outlive it; callers
    /// keeping secret values out of the content store should pass a scratch
    /// store. A file that fails to compile is reported to the log and fails
    /// with the compiler's error.
    pub fn getSecrets(self: Config, io: std.Io, a: std.mem.Allocator, name: []const u8, store: stores.RW) !myccanon.NS {
        const sdir = try self.secretsDir(io);
        defer sdir.close(io);

        const src = try readConfigFile(sdir, io, a, name);
        defer a.free(src);

        // No sources: a secret map is self-contained (its values are
        // literals), like a `--secrets` package (see cmd/secrets.zig loadMap);
        // the spore stdlib is appended by the session.
        var session = try spore.Session.init(a, &.{}, .{ .store = store });
        defer session.deinit();

        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(a));
        defer diags.deinit();
        const pkg = session.buildScript(void, &diags, io, a, src) catch |err| {
            if (diags.count() > 0) reportSecretDiags(io, a, sdir, name, &diags);
            return err;
        };
        if (try pkg.hasMain(io, a, session.ro())) {
            std.log.err("config: secret {s}: must export named values (`.NAME = \"value\"`), not end with an expression", .{name});
            return error.SecretFileInvalid;
        }
        return pkg.ns;
    }
};

/// readConfigFile reads `name.sp` from a config subdirectory (secret/ or
/// http/). The `@` form supplies a bare name; the `.sp` suffix is always added
/// here rather than accepted from the command line. This mirrors the names
/// `listSecrets`/`listHttpSessions` report, which strip the suffix.
fn readConfigFile(dir: std.Io.Dir, io: std.Io, a: std.mem.Allocator, name: []const u8) ![]u8 {
    const file_name = try std.fmt.allocPrint(a, "{s}.sp", .{name});
    defer a.free(file_name);
    return dir.readFileAlloc(io, file_name, a, .unlimited);
}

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
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    diags.renderTo(&buf.writer, .{ .fallback_file = path }) catch return;
    std.log.err("config: {s}: module failed to compile:\n{s}", .{ path, buf.written() });
}

/// reportSecretDiags logs a failed secret compile's diagnostics, prefixed with
/// the secret file's path. Diagnostics carry messages and source offsets only
/// (never the source text), so secret values do not reach the log.
fn reportSecretDiags(io: std.Io, alloc: std.mem.Allocator, sdir: std.Io.Dir, name: []const u8, diags: *const spore.Diagnostics) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = std.Io.Dir.realPath(sdir, io, &path_buf) catch null;
    const dir_path: []const u8 = if (path_len) |n| path_buf[0..n] else "config/secret";
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();
    diags.renderTo(&buf.writer, .{ .include_source = false, .fallback_file = name }) catch return;
    std.log.err("config: {s}/{s}: secret failed to compile:\n{s}", .{ dir_path, name, buf.written() });
}

test "loadPackage compiles the whole config directory as one spore package" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "settings.sp", .data =
        \\.WANT_LOG_LEVEL = "info"
        \\
    });
    // Non-spore files in the directory are invisible to the package.
    try tmp.dir.writeFile(io, .{ .sub_path = "README.md", .data = "not part of the package\n" });

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const config = Config.init(tmp.dir);
    const ns = try config.loadPackage(io, alloc, mem.rw());

    const value = try myccanon.nsGet(io, alloc, mem.ro(), ns, "WANT_LOG_LEVEL");
    try std.testing.expect(value != null);
    const text = try zigcelium.unwrapAnyValue([]u8, io, alloc, mem.ro(), value.?);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("info", text);
}

test "loadPackage compiles an empty config directory to an empty package" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const config = Config.init(tmp.dir);
    const ns = try config.loadPackage(io, alloc, mem.rw());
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

test "getSecret returns the named file's bytes" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "secret");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret/cloudflare.sp", .data = "token\n" });

    const config = Config.init(tmp.dir);
    const bytes = try config.getSecret(io, alloc, "cloudflare");
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("token\n", bytes);
    try std.testing.expectError(error.FileNotFound, config.getSecret(io, alloc, "cloudflare.sp"));
}

test "getSecrets compiles a secret file into its exported map" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "secret");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret/cloudflare.sp", .data =
        \\.CLOUDFLARE_API_TOKEN = "token"
        \\.CLOUDFLARE_ACCOUNT_ID = "acct"
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret/github.sp", .data =
        \\.GITHUB_TOKEN = "gh"
        \\
    });

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const config = Config.init(tmp.dir);
    const ns = try config.getSecrets(io, alloc, "cloudflare", mem.rw());
    const token = (try myccanon.nsGet(io, alloc, mem.ro(), ns, "CLOUDFLARE_API_TOKEN")) orelse return error.MissingExport;
    const token_text = try zigcelium.unwrapAnyValue([]u8, io, alloc, mem.ro(), token);
    defer alloc.free(token_text);
    try std.testing.expectEqualStrings("token", token_text);
    const acct = (try myccanon.nsGet(io, alloc, mem.ro(), ns, "CLOUDFLARE_ACCOUNT_ID")) orelse return error.MissingExport;
    const acct_text = try zigcelium.unwrapAnyValue([]u8, io, alloc, mem.ro(), acct);
    defer alloc.free(acct_text);
    try std.testing.expectEqualStrings("acct", acct_text);

    const gh_ns = try config.getSecrets(io, alloc, "github", mem.rw());
    const gh = (try myccanon.nsGet(io, alloc, mem.ro(), gh_ns, "GITHUB_TOKEN")) orelse return error.MissingExport;
    const gh_text = try zigcelium.unwrapAnyValue([]u8, io, alloc, mem.ro(), gh);
    defer alloc.free(gh_text);
    try std.testing.expectEqualStrings("gh", gh_text);

    // The lookup name is bare; the `.sp` is appended by the config loader.
    try std.testing.expectError(error.FileNotFound, config.getSecrets(io, alloc, "cloudflare.sp", mem.rw()));
}

test "listHttpSessions lists the names in the http directory" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "http");
    try tmp.dir.writeFile(io, .{ .sub_path = "http/github.sp", .data = "https://api.github.com\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "http/cloudflare.sp", .data = "https://api.cloudflare.com\n" });

    const config = Config.init(tmp.dir);
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    try config.listHttpSessions(io, alloc, &names);

    // The appended names come back sorted, and a `.sp` suffix is stripped.
    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    try std.testing.expectEqualStrings("cloudflare", names.items[0]);
    try std.testing.expectEqualStrings("github", names.items[1]);
}

test "listHttpSessions is empty without an http directory" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const config = Config.init(tmp.dir);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    try config.listHttpSessions(io, alloc, &names);
    try std.testing.expectEqual(@as(usize, 0), names.items.len);
}

test "getHttpSession returns the named spec's bytes" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "http");
    try tmp.dir.writeFile(io, .{ .sub_path = "http/github.sp", .data = "https://api.github.com\n" });

    const config = Config.init(tmp.dir);
    const bytes = try config.getHttpSession(io, alloc, "github");
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("https://api.github.com\n", bytes);

    // The `@` lookup name is bare: the loader appends `.sp` itself.
    try std.testing.expectError(error.FileNotFound, config.getHttpSession(io, alloc, "github.sp"));
}

test "loadPackage ignores the secret and http directories" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Neither subdirectory is spore source; if the package compiled them the
    // malformed contents would fail the config load.
    try tmp.dir.createDirPath(io, "secret");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret/token", .data = "not spore\n" });
    try tmp.dir.createDirPath(io, "http");
    try tmp.dir.writeFile(io, .{ .sub_path = "http/github", .data = "https://api.github.com\n" });

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();
    const config = Config.init(tmp.dir);
    _ = try config.loadPackage(io, alloc, mem.rw());
}

test "getSecrets fails for a missing secret" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const config = Config.init(tmp.dir);
    try std.testing.expectError(error.FileNotFound, config.getSecrets(io, alloc, "nope", mem.rw()));
}

test "defaultBudget is 75% of the host's memory and cpu" {
    const budget = try defaultBudget();
    const host = try sys.hostCost();
    try std.testing.expectEqual(host.memory / 4 * 3, budget.memory);
    try std.testing.expectEqual(host.cpu / 4 * 3, budget.cpu);
}

test "budget reads the config's .budget export" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "settings.sp", .data =
        \\Budget = (#Struct {
        \\  .memory = B64
        \\  .cpu = B64
        \\  .timeout = B64
        \\})
        \\.budget = (Budget {
        \\  .memory = 1048576
        \\  .cpu = 2000000
        \\  .timeout = 30
        \\})
        \\
    });

    var mem = stores.Mem.init(alloc);
    defer mem.deinit();

    const config = Config.init(tmp.dir);
    const budget = try config.budget(io, alloc, mem.rw());
    try std.testing.expectEqual(@as(u64, 1048576), budget.memory);
    try std.testing.expectEqual(@as(u64, 2_000_000), budget.cpu);
    try std.testing.expectEqual(@as(u64, 30), budget.timeout);
}
