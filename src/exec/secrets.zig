//! secrets materializes a `.secrets` capability into a private staging
//! directory so a sandbox can read the files. The staging directory lives on a
//! host tmpfs (/dev/shm) where available, so the secret bytes stay in memory;
//! otherwise it falls back to the job scratch. Both the container executor
//! (src/exec/host/host.zig) and the vm executor (src/exec/vm/Executor.zig) use
//! this to mount credentials into their guest.
//!
//! Names are validated as simple file names: non-empty, no '/', not '.' or
//! '..', and no embedded NUL. A key such as `../../escape` cannot leave the
//! staging directory, and a NUL cannot truncate a name in a null-terminated
//! path API.

const std = @import("std");

/// StagedSecrets is one materialized secrets mount: the open staging dir and,
/// when staged on a host tmpfs, the absolute path to remove afterwards. A null
/// path means the dir lives under the job scratch, which the caller's job-dir
/// cleanup removes.
pub const StagedSecrets = struct {
    dir: std.Io.Dir,
    path: ?[]const u8,
};

/// createStagingDir creates a fresh 0700 directory for one secrets mount. It
/// prefers /dev/shm so the secret bytes never land on disk-backed storage, and
/// falls back to the job scratch when no tmpfs is available there.
pub fn createStagingDir(io: std.Io, alloc: std.mem.Allocator, job_dir: std.Io.Dir, n: u32) !StagedSecrets {
    // The staging name must not collide with a concurrent job's; carry a fresh
    // random nonce.
    var nonce_bytes: [8]u8 = undefined;
    std.Io.random(io, &nonce_bytes);
    const nonce = std.mem.readInt(u64, &nonce_bytes, .little);
    const name = try std.fmt.allocPrint(alloc, "secrets-{x}-{d}", .{ nonce, n });
    defer alloc.free(name);

    // A stale dir from a crashed run would otherwise be reused; remove it
    // before recreating.
    const shm_path = try std.fs.path.join(alloc, &.{ "/dev/shm", name });
    std.Io.Dir.cwd().deleteTree(io, shm_path) catch {};
    if (std.Io.Dir.cwd().createDirPath(io, shm_path)) |_| {
        std.Io.Dir.cwd().setFilePermissions(io, shm_path, .fromMode(0o700), .{}) catch {};
        const dir = std.Io.Dir.cwd().openDir(io, shm_path, .{ .iterate = true }) catch |err| {
            alloc.free(shm_path);
            return err;
        };
        return .{ .dir = dir, .path = shm_path };
    } else |_| {
        // No tmpfs at /dev/shm: stage under the job scratch instead.
        alloc.free(shm_path);
        const local = try std.fmt.allocPrint(alloc, "sync-in/{s}", .{name});
        defer alloc.free(local);
        try job_dir.createDirPath(io, local);
        try job_dir.setFilePermissions(io, local, .fromMode(0o700), .{});
        const dir = try job_dir.openDir(io, local, .{ .iterate = true });
        return .{ .dir = dir, .path = null };
    }
}

/// writeDir writes a secrets map into `dir`: one file per entry, mode 0700
/// (OpenSSH accepts no-access-for-others keys, and an executable entry can
/// ship a helper). Every key must be a valid simple file name.
pub fn writeDir(io: std.Io, dir: std.Io.Dir, secrets: std.StringHashMap([]const u8)) !void {
    var it = secrets.iterator();
    while (it.next()) |entry| {
        try writeFile(io, dir, entry.key_ptr.*, entry.value_ptr.*);
    }
}

/// writeFile writes one validated secret entry.
pub fn writeFile(io: std.Io, dir: std.Io.Dir, name: []const u8, data: []const u8) !void {
    try validateName(name);
    const file = try dir.createFile(io, name, .{
        .read = true,
        .truncate = true,
        .permissions = .fromMode(0o700),
    });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

/// validateName rejects a secrets-map key that is not a simple file name.
fn validateName(name: []const u8) !void {
    if (name.len == 0) return error.InvalidSecretName;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return error.InvalidSecretName;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidSecretName;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidSecretName;
}

/// cleanup closes a staged dir and removes it when it was staged on tmpfs.
/// Best-effort, like the rest of run cleanup.
pub fn cleanup(io: std.Io, staged: StagedSecrets) void {
    staged.dir.close(io);
    if (staged.path) |path| std.Io.Dir.cwd().deleteTree(io, path) catch {};
}
