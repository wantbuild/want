const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const stores = @import("stores");
const wantfs = @import("wantfs");
const exec_root = @import("../root.zig");
const upload = @import("upload.zig");

/// fake_ssh is the credential set's ssh: the executor mounts the credential
/// set at $HOME/.ssh and puts that directory first on PATH, so git invokes
/// this instead of a real ssh. It creates the bare "remote" on first use, then
/// runs the remote command locally. There is no network, no real server, and
/// no real key: the id_ed25519 entry is a dummy that only has to exist with
/// private permissions.
const fake_ssh =
    \\#!/usr/bin/sh
    \\# Test ssh stand-in: it never connects anywhere.
    \\test -s "$HOME/.ssh/id_ed25519" || exit 90
    \\test "$(stat -c %a "$HOME/.ssh/id_ed25519")" = "700" || exit 91
    \\repo=/state/remote.git
    \\[ -d "$repo" ] || /usr/bin/git init --bare -q "$repo"
    \\for last; do :; done
    \\exec /usr/bin/sh -c "$last"
    \\
;

/// race_ssh is fake_ssh plus a competing writer: before every receive-pack it
/// adds a commit to the remote branch, so the op's push (whose parent is the
/// tip it fetched) must be rejected as non-fast-forward.
const race_ssh =
    \\#!/usr/bin/sh
    \\test -s "$HOME/.ssh/id_ed25519" || exit 90
    \\repo=/state/remote.git
    \\[ -d "$repo" ] || /usr/bin/git init --bare -q "$repo"
    \\for last; do :; done
    \\case "$last" in
    \\  *git-receive-pack*)
    \\    old=$(/usr/bin/git --git-dir="$repo" rev-parse refs/heads/main)
    \\    tree=$(/usr/bin/git --git-dir="$repo" rev-parse "$old^{tree}")
    \\    race=$(/usr/bin/git --git-dir="$repo" commit-tree "$tree" -p "$old" -m race)
    \\    /usr/bin/git --git-dir="$repo" update-ref refs/heads/main "$race"
    \\    ;;
    \\esac
    \\exec /usr/bin/sh -c "$last"
    \\
;

const url = "ssh://upload@test/state/remote.git";
const ref = "refs/heads/main";

/// The commit identity every run sets on the task.
const author_name = "Test Author";
const author_email = "author@test";
const committer_name = "Test Committer";
const committer_email = "committer@test";

test "upload.git_set_ref pushes an ff-only commit over ssh" {
    if (true) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Scaffold: git and ssh come from the host userland bind mounts.
    std.Io.Dir.accessAbsolute(io, "/usr/bin/git", .{}) catch return error.SkipZigTest;
    std.Io.Dir.accessAbsolute(io, "/usr/bin/sh", .{}) catch return error.SkipZigTest;
    // Every git container runs with a TUN network, which needs the host's tun
    // device.
    std.Io.Dir.accessAbsolute(io, "/dev/net/tun", .{}) catch return error.SkipZigTest;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var system = try sys.System.initTest(tmp.dir, try exec_root.Executor.create(sys.testIo(), alloc));
    defer system.deinit();

    // The fake ssh keeps its bare "remote" in the io executor's state dir,
    // which every upload container gets at /state.
    var tmp_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_abs_len = try tmp.dir.realPath(io, &tmp_abs_buf);
    const remote = try std.fmt.allocPrint(arena, "{s}/exec/io/remote.git", .{tmp_abs_buf[0..tmp_abs_len]});

    // Run 1: the branch does not exist yet, so the op creates it.
    const wo = system.store.rw().wo();
    const tree1 = try makeTree(io, arena, wo, "hello.txt", "first\n");
    const r1 = try runSetRef(&system, io, "first", tree1, try makeCreds(&system, fake_ssh), committer_name, committer_email);
    if (r1.res != .ok) dumpLogs(&system, r1.job, r1.res);
    try std.testing.expect(r1.res == .ok);
    const tip1 = try revParse(io, arena, remote, ref);
    try std.testing.expectEqualStrings("", try parents(io, arena, remote, ref));
    try std.testing.expectEqualStrings("first\n", try showFile(io, arena, remote, ref, "hello.txt"));
    try std.testing.expectEqualStrings("Test Author <author@test> Test Committer <committer@test>", try identity(io, arena, remote, ref));

    // Run 2: the tip exists, so the new commit is its child and the push is a
    // fast-forward. Empty committer fields fall back to the author.
    const tree2 = try makeTree(io, arena, wo, "hello.txt", "second\n");
    const r2 = try runSetRef(&system, io, "second", tree2, try makeCreds(&system, fake_ssh), "", "");
    if (r2.res != .ok) dumpLogs(&system, r2.job, r2.res);
    try std.testing.expect(r2.res == .ok);
    const tip2 = try revParse(io, arena, remote, ref);
    try std.testing.expectEqualStrings(tip1, try parents(io, arena, remote, ref));
    try std.testing.expectEqualStrings("second\n", try showFile(io, arena, remote, ref, "hello.txt"));
    try std.testing.expectEqualStrings("Test Author <author@test> Test Author <author@test>", try identity(io, arena, remote, ref));

    // Run 3: a competing writer advances the branch between the op's fetch and
    // its push, so the op must fail instead of clobbering the other commit.
    const tree3 = try makeTree(io, arena, wo, "hello.txt", "third\n");
    const r3 = try runSetRef(&system, io, "third", tree3, try makeCreds(&system, race_ssh), committer_name, committer_email);
    if (r3.res != .err) dumpLogs(&system, r3.job, r3.res);
    try std.testing.expect(r3.res == .err);
    const tip3 = try revParse(io, arena, remote, ref);
    try std.testing.expect(!std.mem.eql(u8, tip2, tip3));
    try std.testing.expectEqualStrings(tip2, try parents(io, arena, remote, ref));
    // The losing commit never reached the remote: the branch still contains
    // run 1's and run 2's commits.
    const history = try revList(io, arena, remote, ref);
    try std.testing.expect(std.mem.indexOf(u8, history, tip1) != null);
    try std.testing.expect(std.mem.indexOf(u8, history, tip2) != null);
}

fn makeTree(io: std.Io, alloc: std.mem.Allocator, wo: stores.WO, name: []const u8, data: []const u8) !wantfs.Segment {
    var w = try wantfs.Writer.init(alloc, wo);
    defer w.deinit();
    try w.putFile(io, name, 0o100644, data);
    return (try w.flush(io)).clone(std.testing.allocator);
}

/// makeCreds builds and interns the credential set: a dummy private key, a
/// dummy known_hosts, and the test's ssh stand-in.
fn makeCreds(system: *sys.System, ssh_script: []const u8) !sys.System.MycPort {
    var secrets = std.StringHashMap([]const u8).init(std.testing.allocator);
    defer secrets.deinit();
    try secrets.put("id_ed25519", "not-a-real-key\n");
    try secrets.put("known_hosts", "not-a-real-host-key\n");
    try secrets.put("ssh", ssh_script);
    return try system.add_port(.{ .secrets = secrets });
}

fn runSetRef(system: *sys.System, io: std.Io, msg: []const u8, tree: wantfs.Segment, creds: sys.System.MycPort, cname: []const u8, cemail: []const u8) !struct { job: *sys.Job, res: sys.Result } {
    const rw = system.store.rw();
    const wo = rw.wo();
    const task = upload.GitSetRefTask{
        .url = url,
        .ref = ref,
        .commit_msg = msg,
        .commit_tree = tree,
        .author_name = author_name,
        .author_email = author_email,
        .committer_name = cname,
        .committer_email = cemail,
        .creds = creds,
    };
    const op_list = try myccanon.SmallString.init(upload.OP_GIT_SET_REF);
    const input = try exec_root.task_marshaller.makeAnyValue(upload.GitSetRefTask, io, wo, task);
    const spawned = try system.spawn(rw.ro(), .{ .op_name = op_list, .input = input });
    const job = spawned[1];
    const res = try job.await();
    return .{ .job = job, .res = res };
}

/// dumpLogs prints a failed op's Failure and the container logs, which carry
/// the stderr of every git step.
fn dumpLogs(system: *sys.System, job: *sys.Job, res: sys.Result) void {
    const io = std.testing.io;
    const store = system.store.rw().ro();
    if (res == .err) {
        const failure = exec_root.task_marshaller.unwrapAnyValue(exec_root.Failure, io, std.testing.allocator, store, res.err) catch {
            std.debug.print("failure: <unreadable>\n", .{});
            return;
        };
        var code_buf: [128]u8 = undefined;
        var msg_buf: [256]u8 = undefined;
        const code_len = myc.readString(io, store, failure.code, &code_buf) catch 0;
        const msg_len = myc.readString(io, store, failure.message, &msg_buf) catch 0;
        std.debug.print("failure: {s}: {s}\n", .{ code_buf[0..code_len], msg_buf[0..msg_len] });
    }
    var buf: [16 * 1024]u8 = undefined;
    for ([_]sys.LogName{ sys.logName("stderr"), sys.logName("stdout") }) |name| {
        if (job.openLogReader(name)) |lr| {
            const n = lr.readPositional(io, &buf, 0) catch 0;
            std.debug.print("--- {s} ({d} bytes) ---\n{s}\n", .{ name.str(), n, buf[0..n] });
        } else {
            std.debug.print("--- no {s} log ---\n", .{name.str()});
        }
    }
}

fn gitOut(io: std.Io, alloc: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    const res = try std.process.run(alloc, io, .{ .argv = argv });
    if (res.term != .exited or res.term.exited != 0) return error.GitCommandFailed;
    return res.stdout;
}

fn revParse(io: std.Io, alloc: std.mem.Allocator, remote: []const u8, r: []const u8) ![]const u8 {
    const out = try gitOut(io, alloc, &.{ "git", "--git-dir", remote, "rev-parse", r });
    return std.mem.trim(u8, out, " \n\r\t");
}

fn parents(io: std.Io, alloc: std.mem.Allocator, remote: []const u8, r: []const u8) ![]const u8 {
    const out = try gitOut(io, alloc, &.{ "git", "--git-dir", remote, "log", "--format=%P", "-n", "1", r });
    return std.mem.trim(u8, out, " \n\r\t");
}

fn revList(io: std.Io, alloc: std.mem.Allocator, remote: []const u8, r: []const u8) ![]const u8 {
    return gitOut(io, alloc, &.{ "git", "--git-dir", remote, "rev-list", r });
}

fn showFile(io: std.Io, alloc: std.mem.Allocator, remote: []const u8, r: []const u8, path: []const u8) ![]const u8 {
    const spec = try std.fmt.allocPrint(alloc, "{s}:{s}", .{ r, path });
    return gitOut(io, alloc, &.{ "git", "--git-dir", remote, "show", spec });
}

/// identity is the top commit's "author <email> committer <email>" line.
fn identity(io: std.Io, alloc: std.mem.Allocator, remote: []const u8, r: []const u8) ![]const u8 {
    const out = try gitOut(io, alloc, &.{ "git", "--git-dir", remote, "log", "--format=%an <%ae> %cn <%ce>", "-n", "1", r });
    return std.mem.trim(u8, out, " \n\r\t");
}
