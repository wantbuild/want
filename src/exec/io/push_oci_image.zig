//! push_oci_image.zig is the io.push_oci_image operator.
//!
//! The operator pushes a local OCI image layout (the wantfs tree shape
//! download.oci_image, docker.pull, and a podman build all produce) to a
//! registry repository and attaches the given tags to the layout's index.
//! The push is idempotent: blobs, manifests, and tags the registry already
//! holds are skipped, so re-running the op performs only existence checks.
//!
//! The registry credentials travel in the task as a capability port and are
//! resolved here: the port must be a `.secrets` map (a --secrets spore
//! package) carrying username_key and password_key. Secrets stay out of the
//! store: only the port token travels in the task, and the credentials never
//! leave this op.

const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const wantfs = @import("wantfs");
const oci = @import("oci");

pub const OP_PUSH_OCI_IMAGE = "io.push_oci_image";

// op_names is the push image op family, advertised by the io executor.
pub const op_names = [_][]const u8{OP_PUSH_OCI_IMAGE};

/// PushedOCIImage is the operator's result: the digest of the pushed image
/// and the tags that point at it.
pub const PushedOCIImage = oci.PushedImage;

/// username_key is the secrets-map key holding the registry username. A
/// --secrets map supplies it as an export:
///
///   .OCI_USERNAME = "..."
///
/// The op reads it from the credentials port; it never appears in a task or a
/// build context.
pub const username_key = "OCI_USERNAME";

/// password_key is the secrets-map key holding the registry password (or
/// access token) paired with username_key. A --secrets map supplies it as an
/// export:
///
///   .OCI_PASSWORD = "..."
///
/// The op reads it from the credentials port alongside username_key.
pub const password_key = "OCI_PASSWORD";

/// PushOCIImageTask is the input to the io.push_oci_image operator: the
/// registry repository to push to, the tags to attach, the OCI image layout
/// to push, and the credentials port.
///
/// `url` is the registry base URL including the /v2/ API path component, e.g.
/// "https://ghcr.io/v2/"; `repo` is the repository path, e.g. "owner/name".
/// `image` is the layout: index.json, oci-layout, and blobs/ at its root.
/// `secrets` is the port supplied with --secrets and must resolve to a map
/// carrying username_key and password_key.
pub const PushOCIImageTask = struct {
    url: []const u8,
    repo: []const u8,
    /// tags are the tags the pushed image is attached to, e.g. ["v1.2.3",
    /// "latest"]. A tag already pointing at the layout's index is left alone.
    tags: [][]const u8,
    /// image is the OCI image layout tree.
    image: wantfs.Segment,
    /// secrets resolves to a `.secrets` map with username_key and password_key
    /// entries.
    secrets: myc.Port(void, void),
};

/// execPushOCIImage is the io.push_oci_image operator: it resolves the
/// credentials map, loads the image layout, and pushes it to the repository,
/// attaching every tag. Success is never cached (the op has side effects).
pub fn execPushOCIImage(jc: *sys.Ctx, task: PushOCIImageTask) !sys.Result {
    var arena = std.heap.ArenaAllocator.init(jc.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const creds = try resolveCredentials(jc, task.secrets);

    const encoded_repo = try encodeRepoPath(alloc, task.repo);
    const base = try std.fmt.allocPrint(alloc, "{s}{s}", .{ task.url, encoded_repo });
    var client = try oci.Client.init(alloc, jc.io, base, "sha256", .{
        .username = creds.username,
        .password = creds.password,
    });
    defer client.deinit();

    const pushed = client.pushLayout(jc.store.ro(), task.image, task.tags) catch |err| {
        return apiError(jc, &client, err);
    };

    std.log.info("oci: pushed {s} to {s}{s} tags={d}", .{ pushed.digest, task.url, task.repo, task.tags.len });
    return .{ .ok = .{
        .value = try exec_root.task_marshaller.makeAnyValue(oci.PushedImage, jc.io, jc.store.wo(), pushed),
        .do_not_cache = true,
    } };
}

fn isUriUnreserved(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => true,
        else => false,
    };
}

/// encodeRepoPath percent-encodes each OCI repository path segment while
/// preserving the slash separators. Empty, "." and ".." segments are rejected.
fn encodeRepoPath(alloc: std.mem.Allocator, repo: []const u8) ![]u8 {
    if (repo.len == 0) return error.InvalidRepository;
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    var it = std.mem.splitScalar(u8, repo, '/');
    var first = true;
    while (it.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.InvalidRepository;
        if (!first) try out.writer.writeByte('/');
        first = false;
        try std.Uri.Component.percentEncode(&out.writer, segment, isUriUnreserved);
    }
    return out.toOwnedSlice();
}

/// Credentials is the pair of secrets-map values the push op runs with.
const Credentials = struct {
    username: []const u8,
    password: []const u8,
};

// resolveCredentials resolves the credentials port to a username and
// password: the port must be a `.secrets` map (a --secrets spore package)
// carrying both keys. A raw `.secret` port is bytes with nowhere to carry a
// name, so it is rejected.
fn resolveCredentials(jc: *sys.Ctx, port: myc.Port(void, void)) !Credentials {
    const cap = jc.lookupPort(port) orelse return error.UnknownSecretsPort;
    return switch (cap) {
        .secrets => |map| blk: {
            const username = map.get(username_key) orelse return error.MissingOciUsername;
            const password = map.get(password_key) orelse return error.MissingOciPassword;
            if (username.len == 0) return error.MissingOciUsername;
            if (password.len == 0) return error.MissingOciPassword;
            break :blk .{ .username = username, .password = password };
        },
        else => error.InvalidSecretsPort,
    };
}

// apiError turns a Client API failure into the job's Failure result (so the
// message reaches the build log); any other error keeps propagating.
fn apiError(jc: *sys.Ctx, client: *oci.Client, err: anyerror) anyerror!sys.Result {
    if (err != error.OciApi) return err;
    const f = exec_root.Failure{
        .code = try zigcelium.marshal([]const u8, jc.io, jc.store.wo(), "OciApi"),
        .message = try zigcelium.marshal([]const u8, jc.io, jc.store.wo(), client.detail orelse "OCI registry request failed"),
        .trace = try zigcelium.marshal([]const u8, jc.io, jc.store.wo(), ""),
    };
    return .{ .err = try exec_root.task_marshaller.makeAnyValue(exec_root.Failure, jc.io, jc.store.wo(), f) };
}
