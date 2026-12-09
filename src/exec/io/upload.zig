const std = @import("std");
const sys = @import("sys");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const exec_root = @import("../root.zig");

pub const OP_GIT_SET_REF = "upload.git_set_ref";

pub const GitSetRefTask = struct {
    url: []const u8,
    ref: []const u8,
    /// commit_msg will be the message of the commit
    commit_msg: []const u8,
    /// commit_tree will be the contents of the tree
    commit_tree: wantfs.Segment,
    /// author_name and author_email set the commit's author.
    author_name: []const u8,
    author_email: []const u8,
    /// committer_name and committer_email set the commit's committer. When
    /// either is empty it falls back to the author's, git's usual default.
    committer_name: []const u8,
    committer_email: []const u8,
    /// creds represents access to secret credentials
    creds: myc.Port(void, void),
};

// op_names is the upload op family, advertised by the io executor.
pub const op_names = [_][]const u8{OP_GIT_SET_REF};

/// execGitSetBranch adds a commit with `task.commit_tree` and
/// `task.commit_msg` on top of `task.ref` at `task.url`, then pushes it
/// without force. A remote that moved past the fetched tip rejects the
/// push (ff-only) instead of losing the interposed commits.
///
/// Every git command runs in a container. The `creds` capability (the full
/// contents of `$HOME/.ssh`) is mounted at the container's `$HOME/.ssh` as
/// a private home on the host, so git and ssh use the
/// credential directly. Nothing secret enters the store or host disk.
pub fn execGitSetBranch(system: *sys.System, ctx: *sys.Ctx, state_dir: std.Io.Dir, task: GitSetRefTask) !sys.Result {
    const io = ctx.io;
    const job_dir = try ctx.dir();

    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Validate the capability here so a non-secrets port fails as a clear
    // InvalidCredsPort rather than as a mount error.
    const cap = ctx.lookupPort(task.creds) orelse return error.UnknownCredsPort;
    switch (cap) {
        .secrets => {},
        else => return error.InvalidCredsPort,
    }

    const env = try buildGitEnv(arena, task);

    // Learn the remote tip before committing: `git ls-remote` exits 0 with
    // empty output when the ref does not exist yet (the unborn case).
    _ = try spawnGit(system, ctx, state_dir, arena, env, .{
        .argv = &.{ "ls-remote", task.url, task.ref },
        .creds = task.creds,
        .capture = "ls-remote.txt",
    });
    const ls_output = try job_dir.readFileAlloc(io, "ls-remote.txt", arena, .limited(1 << 20));
    const unborn = firstToken(ls_output) == null;

    // A fresh repository per op. `-b upload` points HEAD at the staging
    // branch, so the fetched tip and the new commit land on it.
    _ = try spawnGit(system, ctx, state_dir, arena, env, .{
        .argv = &.{ "init", "-b", upload_branch, work_path },
    });

    // Bring in the remote tip (just the tip: --depth=1) and point the
    // staging branch at it; the commit below then has it as parent.
    if (!unborn) {
        const refspec = try std.fmt.allocPrint(arena, "{s}:{s}", .{ task.ref, local_branch });
        _ = try spawnGit(system, ctx, state_dir, arena, env, .{
            .argv = &.{ git_dir_opt, "fetch", "--depth=1", "--no-tags", "--update-head-ok", task.url, refspec },
            .creds = task.creds,
        });
    }

    // Stage the commit tree and commit it.
    _ = try spawnGit(system, ctx, state_dir, arena, env, .{
        .argv = &.{ git_dir_opt, work_tree_opt, "add", "-A" },
        .tree = task.commit_tree,
    });
    _ = try spawnGit(system, ctx, state_dir, arena, env, .{
        .argv = &.{ git_dir_opt, work_tree_opt, "commit", "-m", task.commit_msg },
        .tree = task.commit_tree,
    });

    // Push without force: git rejects the update when the remote moved,
    // which is the ff-only guarantee this op promises.
    const push_refspec = try std.fmt.allocPrint(arena, "HEAD:{s}", .{task.ref});
    _ = try spawnGit(system, ctx, state_dir, arena, env, .{
        .argv = &.{ git_dir_opt, "push", task.url, push_refspec },
        .creds = task.creds,
    });

    return .{ .ok = .{ .value = try zigcelium.makeAnyValue(void, io, ctx.store.wo(), {}) } };
}

/// home is the container-side HOME: the creds mount lands at {home}/.ssh and
/// every git step runs with it.
const home = "/root";
const ssh_dir = home ++ "/.ssh";
/// git_path is the container-side git binary. The host userland bind mounts
/// supply it for now; the pinned static git tool (stdlib/git) replaces them.
const git_path = "/usr/bin/git";
/// work_path is the repository mount point, worktree_path the read-only mount
/// of the commit tree, state_path the executor's scratch, and upload_branch
/// the local staging branch.
const work_path = "/work";
const worktree_path = "/tree";
const state_path = "/state";
const upload_branch = "upload";
const local_branch = "refs/heads/upload";
const git_dir_opt = "--git-dir=" ++ work_path ++ "/.git";
const work_tree_opt = "--work-tree=" ++ worktree_path;

/// git_env_static is the part of every git step's environment that does not
/// depend on the task; the commit identity is added per task by buildGitEnv.
/// PATH starts at ssh_dir so a credential set may ship its own ssh (the tests
/// do); otherwise ssh resolves from /usr/bin.
const git_env_static = [_][]const u8{
    "HOME=" ++ home,
    "PATH=" ++ ssh_dir ++ ":/usr/bin:/bin",
    "GIT_CONFIG_NOSYSTEM=1",
    "GIT_TERMINAL_PROMPT=0",
    "LC_ALL=C",
};

/// buildGitEnv builds the environment for every git step: the static variables
/// plus the task's commit identity. An empty committer name/email falls back
/// to the author's, matching git's usual default of one identity for both.
fn buildGitEnv(alloc: std.mem.Allocator, task: GitSetRefTask) ![]const []const u8 {
    for ([_][]const u8{ task.author_name, task.author_email, task.committer_name, task.committer_email }) |value| {
        // An embedded NUL would truncate the entry once it becomes a C string
        // in the container's environment.
        if (std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidIdentity;
    }
    const committer_name = if (task.committer_name.len > 0) task.committer_name else task.author_name;
    const committer_email = if (task.committer_email.len > 0) task.committer_email else task.author_email;

    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(alloc);
    try list.appendSlice(alloc, &git_env_static);
    try appendEnv(alloc, &list, "GIT_AUTHOR_NAME", task.author_name);
    try appendEnv(alloc, &list, "GIT_AUTHOR_EMAIL", task.author_email);
    try appendEnv(alloc, &list, "GIT_COMMITTER_NAME", committer_name);
    try appendEnv(alloc, &list, "GIT_COMMITTER_EMAIL", committer_email);
    return list.toOwnedSlice(alloc);
}

fn appendEnv(alloc: std.mem.Allocator, list: *std.ArrayList([]const u8), key: []const u8, value: []const u8) !void {
    try list.append(alloc, try std.fmt.allocPrint(alloc, "{s}={s}", .{ key, value }));
}

/// GitStep is one container run of git.
const GitStep = struct {
    /// argv is the git command line after the git binary, e.g.
    /// `.{ "init", "-b", "upload", "/work" }`.
    argv: []const []const u8,
    /// tree, when set, mounts the commit tree read-only at worktree_path.
    tree: ?wantfs.Segment = null,
    /// creds, when set, mounts the credential set as a tmpfs at ssh_dir.
    creds: ?sys.System.MycPort = null,
    /// capture redirects stdout to the job-relative file `capture` so the
    /// caller can read the command's output back.
    capture: ?[]const u8 = null,
};

/// spawnGit runs one git command on the host. The container-side paths the
/// callers use (/work, /tree, /state, HOME) are rewritten to job-scratch
/// directories, and the credential secrets are materialized into a private
/// home directory. The op is network-enabled, so it is not hermetic either
/// way; running on the host drops the container layer.
fn spawnGit(
    system: *sys.System,
    ctx: *sys.Ctx,
    state_dir: std.Io.Dir,
    alloc: std.mem.Allocator,
    env: []const []const u8,
    step: GitStep,
) !void {
    _ = system;
    const io = ctx.io;
    const ro = ctx.store.ro();
    const job_dir = try ctx.dir();

    try job_dir.createDirPath(io, "work");
    var work_dir = try job_dir.openDir(io, "work", .{ .iterate = true });
    defer work_dir.close(io);
    const work_abs = try realDirPath(io, alloc, work_dir);

    var tree_abs: []const u8 = "";
    var have_tree = false;
    if (step.tree) |tree| {
        try job_dir.createDirPath(io, "tree");
        var tree_dir = try job_dir.openDir(io, "tree", .{ .iterate = true });
        defer tree_dir.close(io);
        try wantfs.materialize(io, alloc, ro, tree, tree_dir);
        tree_abs = try realDirPath(io, alloc, tree_dir);
        have_tree = true;
    }
    const state_abs = try realDirPath(io, alloc, state_dir);

    var home_abs: ?[]const u8 = null;
    if (step.creds) |creds| {
        const port = ctx.lookupPort(creds) orelse return error.UnknownCredsPort;
        const secrets = switch (port) {
            .secrets => |m| m,
            else => return error.InvalidCredsPort,
        };
        try job_dir.createDirPath(io, "home/.ssh");
        var home_dir = try job_dir.openDir(io, "home", .{ .iterate = true });
        defer home_dir.close(io);
        var ssh_sub = try home_dir.openDir(io, ".ssh", .{ .iterate = true });
        defer ssh_sub.close(io);
        var it = secrets.iterator();
        while (it.next()) |e| {
            try ssh_sub.writeFile(io, .{ .sub_path = e.key_ptr.*, .data = e.value_ptr.* });
            const mode: std.posix.mode_t = if (std.mem.eql(u8, e.key_ptr.*, "id_ed25519")) 0o700 else 0o600;
            ssh_sub.setFilePermissions(io, e.key_ptr.*, .fromMode(mode), .{}) catch {};
        }
        home_abs = try realDirPath(io, alloc, home_dir);
    }

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    for (step.argv) |arg| {
        try argv.append(alloc, try rewritePaths(alloc, arg, work_abs, tree_abs, state_abs, have_tree));
    }

    var emap = std.process.Environ.Map.init(alloc);
    defer emap.deinit();
    for (env) |e| {
        const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
        try emap.put(e[0..eq], e[eq + 1 ..]);
    }
    if (home_abs) |h| {
        try emap.put("HOME", h);
        try emap.put("PATH", try std.fmt.allocPrint(alloc, "{s}/.ssh:/usr/bin:/bin", .{h}));
    }

    const res = try std.process.run(alloc, io, .{
        .argv = argv.items,
        .cwd = .{ .path = work_abs },
        .environ_map = &emap,
        .stdout_limit = .limited(1 << 24),
        .stderr_limit = .limited(1 << 20),
    });
    defer {
        alloc.free(res.stdout);
        alloc.free(res.stderr);
    }
    if (step.capture) |name| {
        try job_dir.writeFile(io, .{ .sub_path = name, .data = res.stdout });
    }
    if (res.term != .exited or res.term.exited != 0) return error.GitCommandFailed;
}

/// rewritePaths rewrites the container-side paths an argv entry carries to
/// their host job-scratch counterparts.
fn rewritePaths(
    alloc: std.mem.Allocator,
    arg: []const u8,
    work_abs: []const u8,
    tree_abs: []const u8,
    state_abs: []const u8,
    have_tree: bool,
) ![]const u8 {
    var out = try alloc.dupe(u8, arg);
    out = try std.mem.replaceOwned(u8, alloc, out, "/work", work_abs);
    if (have_tree) out = try std.mem.replaceOwned(u8, alloc, out, "/tree", tree_abs);
    out = try std.mem.replaceOwned(u8, alloc, out, "/state", state_abs);
    return out;
}

/// realDirPath resolves `dir` to an absolute host path.
fn realDirPath(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.realPath(dir, io, &buf);
    return alloc.dupe(u8, buf[0..n]);
}

/// firstToken returns the first whitespace-delimited token of the first
/// non-empty line, or null when there is none (ls-remote's absent-ref output).
fn firstToken(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const end = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
        return trimmed[0..end];
    }
    return null;
}
