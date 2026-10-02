const std = @import("std");
const sys = @import("sys");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const zigcelium = @import("zigcelium");
const git = @import("git");
const wantfs = @import("wantfs");
const exec_root = @import("../root.zig");
const linux_exec = @import("../linux/linux.zig");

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

pub const Executor = struct {
    state_dir: std.Io.Dir,
    /// linux is the shared linux executor, borrowed from the root executor: the
    /// upload ops run git inside a container (cspawn) rather than on the host.
    linux: *linux_exec.Executor,

    pub fn init(state_dir: std.Io.Dir, linexec: *linux_exec.Executor) Executor {
        return .{
            .state_dir = state_dir,
            .linux = linexec,
        };
    }

    pub const op_names = [_][]const u8{OP_GIT_SET_REF};

    /// ops writes all the supported operations to out.
    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myccanon.SmallString)) !void {
        _ = io;
        _ = s;
        for (op_names) |name| {
            try out.append(try myccanon.SmallString.init(name));
        }
    }

    pub fn exec(self: *Executor, ctx: *sys.Ctx, task: sys.Task) !sys.Result {
        var arena = std.heap.ArenaAllocator.init(ctx.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{
                .{ "git_set_ref", OP_GIT_SET_REF, GitSetRefTask },
            },
            exec_root.task_marshaller,
            alloc,
            ctx.io,
            ctx.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .git_set_ref => |t| try self.execGitSetBranch(ctx, t),
        };
    }

    /// execGitSetBranch adds a commit with `task.commit_tree` and
    /// `task.commit_msg` on top of `task.ref` at `task.url`, then pushes it
    /// without force. A remote that moved past the fetched tip rejects the
    /// push (ff-only) instead of losing the interposed commits.
    ///
    /// Every git command runs in a container. The `creds` capability (the full
    /// contents of `$HOME/.ssh`) is mounted at the container's `$HOME/.ssh` as
    /// a tmpfs the linux executor unpacks from a memfd, so git and ssh use the
    /// credential directly. Nothing secret enters the store or host disk.
    pub fn execGitSetBranch(self: *Executor, ctx: *sys.Ctx, task: GitSetRefTask) !sys.Result {
        const io = ctx.io;
        const system = ctx.system();

        var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Validate the capability here so a non-secrets port fails as a clear
        // InvalidCredsPort rather than as a mount error.
        const cap = system.get_port(task.creds) orelse return error.UnknownCredsPort;
        switch (cap) {
            .secrets => {},
            else => return error.InvalidCredsPort,
        }

        const env = try buildGitEnv(arena, task);

        // Learn the remote tip before committing: `git ls-remote` exits 0 with
        // empty output when the ref does not exist yet (the unborn case).
        _ = try spawnGit(self, ctx, arena, env, .{
            .argv = &.{ "ls-remote", task.url, task.ref },
            .creds = task.creds,
            .capture = "ls-remote.txt",
        });
        const ls_output = try ctx.dir().readFileAlloc(io, "ls-remote.txt", arena, .limited(1 << 20));
        const unborn = firstToken(ls_output) == null;

        // A fresh repository per op. `-b upload` points HEAD at the staging
        // branch, so the fetched tip and the new commit land on it.
        _ = try spawnGit(self, ctx, arena, env, .{
            .argv = &.{ "init", "-b", upload_branch, work_path },
        });

        // Bring in the remote tip (just the tip: --depth=1) and point the
        // staging branch at it; the commit below then has it as parent.
        if (!unborn) {
            const refspec = try std.fmt.allocPrint(arena, "{s}:{s}", .{ task.ref, local_branch });
            _ = try spawnGit(self, ctx, arena, env, .{
                .argv = &.{ git_dir_opt, "fetch", "--depth=1", "--no-tags", "--update-head-ok", task.url, refspec },
                .creds = task.creds,
            });
        }

        // Stage the commit tree and commit it.
        _ = try spawnGit(self, ctx, arena, env, .{
            .argv = &.{ git_dir_opt, work_tree_opt, "add", "-A" },
            .tree = task.commit_tree,
        });
        _ = try spawnGit(self, ctx, arena, env, .{
            .argv = &.{ git_dir_opt, work_tree_opt, "commit", "-m", task.commit_msg },
            .tree = task.commit_tree,
        });

        // Push without force: git rejects the update when the remote moved,
        // which is the ff-only guarantee this op promises.
        const push_refspec = try std.fmt.allocPrint(arena, "HEAD:{s}", .{task.ref});
        _ = try spawnGit(self, ctx, arena, env, .{
            .argv = &.{ git_dir_opt, "push", task.url, push_refspec },
            .creds = task.creds,
        });

        return .{ .ok = .{ .value = try zigcelium.makeAnyValue(void, io, ctx.store.wo(), {}) } };
    }
};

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

/// spawnGit runs one git command in a container. It returns the container's
/// result and fails with error.GitCommandFailed on a nonzero exit.
fn spawnGit(
    self: *Executor,
    ctx: *sys.Ctx,
    alloc: std.mem.Allocator,
    env: []const []const u8,
    step: GitStep,
) !linux_exec.CSpawnResult {
    const io = ctx.io;
    const system = ctx.system();
    const wo = ctx.store.wo();

    // Networking: every git step gets a TUN interface backed by an internet
    // capability, so ssh can reach real remotes. The capability is interned
    // here (like download.checked's) and dropped after the run.
    const internet = try system.add_port(.{ .internet = {} });
    defer system.drop_port(internet);
    var networks = [_]linux_exec.CSpawnTask.NetworkConfig{
        .{ .name = "eth0", .backend = .{ .internet = internet } },
    };

    // Host userland for git and ssh. TODO: replace with the pinned static
    // tools. The credential set may ship its own ssh (the tests do), so tests
    // never touch a real ssh or a real server.
    const usr_port = try system.add_port(.{ .host_ro = "/usr" });
    defer system.drop_port(usr_port);
    const lib64_port = try system.add_port(.{ .host_ro = "/lib64" });
    defer system.drop_port(lib64_port);

    // The work dir is a subdir of the job scratch (bound read-write at
    // work_path), so repository state is visible host-side while it exists.
    try ctx.dir().createDirPath(io, "work");
    const work_dir = try ctx.dir().openDir(io, "work", .{});
    defer work_dir.close(io);
    var work_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const work_abs_len = try std.Io.Dir.realPath(work_dir, io, &work_abs_buf);
    const work_port = try system.add_port(.{ .host_rw = work_abs_buf[0..work_abs_len] });
    defer system.drop_port(work_port);

    // The executor's own scratch, shared across jobs of this executor.
    var state_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const state_abs_len = try std.Io.Dir.realPath(self.state_dir, io, &state_abs_buf);
    const state_port = try system.add_port(.{ .host_rw = state_abs_buf[0..state_abs_len] });
    defer system.drop_port(state_port);

    var mounts: std.ArrayList(linux_exec.CSpawnTask.Mount) = .empty;
    defer mounts.deinit(alloc);
    try mounts.append(alloc, .{ .dst = "/usr", .src = .{ .port = usr_port } });
    try mounts.append(alloc, .{ .dst = "/lib64", .src = .{ .port = lib64_port } });
    try mounts.append(alloc, .{ .dst = work_path, .src = .{ .port = work_port } });
    try mounts.append(alloc, .{ .dst = state_path, .src = .{ .port = state_port } });
    // git opens /dev/null even for plumbing-free commands like init.
    try mounts.append(alloc, .{ .dst = "/dev/null", .src = .devnull });

    // Host TLS trust store plus name resolution, so https remotes and
    // hostname ssh URLs work. Paths the host does not have are skipped; ssh to
    // an address still works without them. The ports stay alive until the run
    // has resolved them.
    var etc_ports: std.ArrayList(sys.System.MycPort) = .empty;
    defer {
        for (etc_ports.items) |port| system.drop_port(port);
        etc_ports.deinit(alloc);
    }
    for ([_][]const u8{ "/etc/ssl", "/etc/resolv.conf", "/etc/hosts" }) |path| {
        std.Io.Dir.accessAbsolute(io, path, .{}) catch continue;
        const port = try system.add_port(.{ .host_ro = path });
        try etc_ports.append(alloc, port);
        try mounts.append(alloc, .{ .dst = path, .src = .{ .port = port } });
    }

    if (step.tree) |tree| {
        try mounts.append(alloc, .{ .dst = worktree_path, .src = .{ .snapshot = tree } });
    }
    if (step.creds) |creds| {
        try mounts.append(alloc, .{ .dst = ssh_dir, .src = .{ .port = creds } });
    }

    // argv: git <args...>.
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, "git");
    try argv.appendSlice(alloc, step.argv);

    // Capture mode writes stdout to a job file; otherwise stdout goes to the
    // job log like stderr.
    var stdout: linux_exec.CSpawnTask.Output = .log;
    var stdout_port: ?sys.System.MycPort = null;
    defer if (stdout_port) |p| system.drop_port(p);
    if (step.capture) |name| {
        const file = try ctx.dir().createFile(io, name, .{ .truncate = true });
        const writer = try alloc.create(std.Io.File.Writer);
        const writer_buf = try alloc.create([4096]u8);
        writer.* = std.Io.File.Writer.init(file, io, writer_buf);
        stdout_port = try system.add_port(.{ .stdout = &writer.interface });
        stdout = .{ .port = stdout_port.? };
    }

    const cspawn_task = linux_exec.CSpawnTask{
        .init = .{ .path = git_path },
        .args = argv.items,
        .env = env,
        .wd = "/",
        .mounts = mounts.items,
        .network = networks[0..],
        .stdin = .closed,
        .stderr = .log,
        .stdout = stdout,
    };
    const linux_task = sys.Task{
        .op_name = try myccanon.SmallString.init("linux.cspawn"),
        .input = try exec_root.task_marshaller.makeAnyValue(linux_exec.CSpawnTask, io, wo, cspawn_task),
    };
    const res = try self.linux.exec(ctx, linux_task);
    const ok_result = switch (res) {
        .ok => |ok| ok,
        .err => return error.GitCommandFailed,
    };
    const result = try exec_root.task_marshaller.unwrapAnyValue(linux_exec.CSpawnResult, io, alloc, ctx.store.ro(), ok_result.value);
    if (result.exit_code != 0) return error.GitCommandFailed;
    return result;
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

test {
    _ = @import("test.zig");
}
