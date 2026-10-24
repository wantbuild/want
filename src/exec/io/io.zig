//! io is the network-IO executor package: the download.* ops (http fetches,
//! archive expansion, OCI image pulls, checked callbacks, git commit trees),
//! the upload.* op (pushing a commit to a remote ref), the io.push_oci_image
//! op (pushing an OCI image layout to a registry), and the
//! io.push_github_release and upload.cloudflare_pages_deploy ops (publishing
//! an asset tree to a GitHub release or to Cloudflare Pages). The GitHub and
//! Cloudflare clients themselves live under src/3p; this package wires them
//! into the executor. The ops used to be separate executors under
//! src/exec/download and src/exec/upload; they share one op table, one dispatch
//! point, and one state directory here.
//!
//! The download/upload op names are unchanged: a spore program still asks for
//! download.file, download.tree, download.oci_image, download.checked,
//! download.git_commit_tree, upload.git_set_ref, io.push_oci_image, and
//! io.push_github_release.

const std = @import("std");
const sys = @import("sys");
const myccanon = @import("myccanon");
const stores = @import("stores");
const wantfs = @import("wantfs");
const lmdb = @import("lmdb");

const exec_root = @import("../root.zig");
const linux_exec = @import("../linux/linux.zig");

pub const download = @import("download.zig");
pub const upload = @import("upload.zig");
pub const github = @import("github");
pub const cloudflare = @import("cloudflare");
pub const push_oci_image = @import("push_oci_image.zig");

/// Executor runs every download.*, upload.*, github, io.push_oci_image, and
/// cloudflare op.
pub const Executor = struct {
    /// state_dir is the executor's persistent scratch. upload ops mount it
    /// into their container at /state; download ops do not use it directly.
    state_dir: std.Io.Dir,
    /// git_import_cache is the persistent git object cache (blob extents,
    /// parsed trees, and imported commit roots) shared by every
    /// download.git_commit_tree import this executor runs. It lives in the
    /// runtime LMDB environment, in named tables separate from the executor
    /// caches; git objects are immutable, so entries never go stale.
    git_import_cache: wantfs.GitImporter.Cache,
    /// linux is the shared linux executor, borrowed from the root executor:
    /// upload ops run git inside a container (linux.cspawn), not on the host.
    linux: *linux_exec.Executor,
    /// pages_base is the Cloudflare API base URL the Pages op talks to.
    /// Production leaves the default; tests point it at a loopback mock.
    pages_base: []const u8 = cloudflare.default_api_base,
    /// github_api_base is the GitHub REST API base URL the release upload op
    /// talks to. Production leaves the default; tests point it at a loopback
    /// mock (the release response's upload_url then points at the mock too).
    github_api_base: []const u8 = github.default_api_base,

    pub fn init(state_dir: std.Io.Dir, lmdb_env: lmdb.Environment, linux: *linux_exec.Executor) !Executor {
        return .{
            .state_dir = state_dir,
            .git_import_cache = try wantfs.GitImporter.Cache.init(lmdb_env),
            .linux = linux,
        };
    }

    /// deinit releases the executor's state. The LMDB environment is
    /// caller-owned and is not closed here (see GitImporter.Cache.deinit).
    pub fn deinit(self: *Executor) void {
        self.git_import_cache.deinit();
    }

    pub const op_names = download.op_names ++ upload.op_names ++ github.op_names ++ push_oci_image.op_names ++ cloudflare.op_names;

    pub fn ops(io: std.Io, s: stores.WO, out: *std.array_list.Managed(myccanon.SmallString)) !void {
        _ = io;
        _ = s;
        for (op_names) |name| {
            try out.append(try myccanon.SmallString.init(name));
        }
    }

    pub fn exec(self: *Executor, system: *sys.System, jc: *sys.Ctx, task: sys.Task) !sys.Result {
        var arena = std.heap.ArenaAllocator.init(jc.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const taskUnion = try sys.unmarshalTask(
            .{
                .{ "file", download.OP_FILE, download.FileTask },
                .{ "tree", download.OP_TREE, download.TreeTask },
                .{ "oci_image", download.OP_OCI_IMAGE, download.OCIImageTask },
                .{ "checked", download.OP_CHECKED, download.CheckedTask },
                .{ "git_commit_tree", download.OP_GIT_COMMIT_TREE, download.GitCommitTreeTask },
                .{ "git_set_ref", upload.OP_GIT_SET_REF, upload.GitSetRefTask },
                .{ "push_github_release", github.OP_PUSH_GITHUB_RELEASE, github.ReleaseUploadTask },
                .{ "push_oci_image", push_oci_image.OP_PUSH_OCI_IMAGE, push_oci_image.PushOCIImageTask },
                .{ "pages_deploy", cloudflare.OP_PAGES_DEPLOY, cloudflare.PagesDeployTask },
            },
            exec_root.task_marshaller,
            alloc,
            jc.io,
            jc.store.ro(),
            task,
        );
        return switch (taskUnion) {
            .file => |t| try download.execFile(jc, t),
            .tree => |t| try download.execTree(jc, t),
            .oci_image => |t| try download.execOciImage(jc, t),
            .checked => |t| try download.execChecked(system, jc, t),
            .git_commit_tree => |t| try download.execGitCommitTree(&self.git_import_cache, jc, t),
            .git_set_ref => |t| try upload.execGitSetBranch(system, jc, self.linux, self.state_dir, t),
            .push_github_release => |t| try github.execReleaseUpload(jc, self.github_api_base, t),
            .push_oci_image => |t| try push_oci_image.execPushOCIImage(jc, t),
            .pages_deploy => |t| try cloudflare.execPagesDeploy(jc, self.pages_base, t),
        };
    }
};

test "io executor advertises its ops" {
    try std.testing.expectEqualStrings("download.file", Executor.op_names[0]);
    try std.testing.expectEqualStrings("download.tree", Executor.op_names[1]);
    try std.testing.expectEqualStrings("download.oci_image", Executor.op_names[2]);
    try std.testing.expectEqualStrings("download.checked", Executor.op_names[3]);
    try std.testing.expectEqualStrings("download.git_commit_tree", Executor.op_names[4]);
    try std.testing.expectEqualStrings("upload.git_set_ref", Executor.op_names[5]);
    try std.testing.expectEqualStrings("io.push_github_release", Executor.op_names[6]);
    try std.testing.expectEqualStrings("io.push_oci_image", Executor.op_names[7]);
    try std.testing.expectEqualStrings("upload.cloudflare_pages_deploy", Executor.op_names[8]);

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var store = stores.Mem.init(alloc);
    defer store.deinit();

    var ops = std.array_list.Managed(myccanon.SmallString).init(alloc);
    defer ops.deinit();
    try Executor.ops(io, store.wo(), &ops);
    try std.testing.expectEqual(@as(usize, 9), ops.items.len);
}

test {
    _ = @import("download_test.zig");
    _ = @import("upload_test.zig");
    _ = @import("push_oci_image_test.zig");
}
