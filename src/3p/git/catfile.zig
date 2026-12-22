const std = @import("std");
const git = @import("git.zig");

const CatFile = @This();

/// The longest `git cat-file --batch` header line we accept (without its
/// terminating newline). The header is `<oid> <type> <size>`; a full sha256
/// id, a type name, and a usize size fit easily.
const max_header_len = 256;
const io_buffer_len = 64 * 1024;

alloc: std.mem.Allocator,
child: std.process.Child,
stdin: std.Io.File.Writer,
stdout: std.Io.File.Reader,
in_buf: []u8,
out_buf: []u8,
/// lock serializes request/response exchanges so one CatFile can be shared by
/// concurrent callers. The `git cat-file --batch` protocol pairs one output
/// with each input in order, so a caller must finish reading its response
/// before another request is written.
lock: std.Io.Mutex = .init,

/// init spawns `git cat-file --batch` in `dir` and returns a handle for
/// requesting objects from it. The child process stays alive until deinit;
/// callers share one process instead of spawning `git cat-file` per object.
/// The returned handle is safe to move after init because its buffers live on
/// the heap and the reader/writer refer to those stable slices.
pub fn init(io: std.Io, alloc: std.mem.Allocator, dir: std.Io.Dir) !CatFile {
    const in_buf = try alloc.alloc(u8, io_buffer_len);
    errdefer alloc.free(in_buf);
    const out_buf = try alloc.alloc(u8, io_buffer_len);
    errdefer alloc.free(out_buf);

    var child = try std.process.spawn(io, .{
        .argv = &.{ "git", "cat-file", "--batch" },
        .cwd = .{ .dir = dir },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    errdefer child.kill(io);

    return .{
        .alloc = alloc,
        .child = child,
        .stdin = std.Io.File.Writer.initStreaming(child.stdin.?, io, in_buf),
        .stdout = std.Io.File.Reader.initStreaming(child.stdout.?, io, out_buf),
        .in_buf = in_buf,
        .out_buf = out_buf,
    };
}

/// deinit closes the pipes, waits for the child to exit, and frees the I/O
/// buffers. If the child does not exit cleanly it is killed.
pub fn deinit(self: *CatFile, io: std.Io) void {
    self.stdin.interface.flush() catch {};
    // Close both pipe ends so cat-file sees EOF and exits, and so a pending
    // response cannot block the child on a full pipe while wait reaps it.
    // Clearing the child's fields prevents wait/kill cleanup from closing the
    // fds twice.
    if (self.child.stdin) |stdin_file| {
        stdin_file.close(io);
        self.child.stdin = null;
    }
    if (self.child.stdout) |stdout_file| {
        stdout_file.close(io);
        self.child.stdout = null;
    }
    if (self.child.wait(io)) |_| {} else |_| {
        self.child.kill(io);
    }
    self.alloc.free(self.in_buf);
    self.alloc.free(self.out_buf);
    self.* = undefined;
}

/// getObject fetches `id` through the batch process. The returned object owns
/// its memory through `a` (blobs in `a`, tree entry names and slices in `a`).
/// It returns error.ObjectNotFound when git reports the object missing; the
/// process remains synchronized and usable for later requests.
pub fn getObject(self: *CatFile, io: std.Io, a: std.mem.Allocator, id: git.ID) !git.Object {
    self.lock.lockUncancelable(io);
    defer self.lock.unlock(io);

    var hex_buf: [git.MAX_HEX_LEN]u8 = undefined;
    const hex = id.hex(&hex_buf);
    try self.stdin.interface.writeAll(hex);
    try self.stdin.interface.writeByte('\n');
    try self.stdin.interface.flush();

    const header = (try self.stdout.interface.takeDelimiter('\n')) orelse return error.CatFileClosed;
    if (header.len > max_header_len) return error.InvalidCatFileResponse;

    var tokens = std.mem.splitScalar(u8, header, ' ');
    _ = tokens.next() orelse return error.InvalidCatFileResponse;
    const kind = tokens.next() orelse return error.InvalidCatFileResponse;
    if (std.mem.eql(u8, kind, "missing")) return error.ObjectNotFound;
    const size_text = tokens.next() orelse return error.InvalidCatFileResponse;
    if (tokens.next() != null) return error.InvalidCatFileResponse;
    const size = std.fmt.parseInt(usize, size_text, 10) catch return error.InvalidCatFileResponse;

    const data = try a.alloc(u8, size);
    errdefer a.free(data);
    try self.stdout.interface.readSliceAll(data);
    const terminator = try self.stdout.interface.takeByte();
    if (terminator != '\n') return error.InvalidCatFileResponse;

    if (std.mem.eql(u8, kind, "blob")) return .{ .blob = data };
    if (std.mem.eql(u8, kind, "commit")) {
        defer a.free(data);
        return .{ .commit = try git.Commit.parse(data) };
    }
    if (std.mem.eql(u8, kind, "tree")) {
        defer a.free(data);
        // Batch mode returns raw object contents, so trees are in the binary
        // format rather than `git cat-file -p`'s pretty-printed form.
        return .{ .tree = try git.Tree.parseRaw(a, data, id.byteLen()) };
    }
    return error.UnsupportedObjectType;
}

test "CatFile reads packed objects and stays usable after a miss" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try git.runCmd(io, alloc, tmp.dir, &.{ "git", "init", "-q" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hello.txt", .data = "hello batch\n" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/nested.txt", .data = "nested\n" });
    try git.runCmd(io, alloc, tmp.dir, &.{ "git", "add", "." });
    try git.runCmd(io, alloc, tmp.dir, &.{
        "git", "-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", "init",
    });
    // Pack the objects so the test exercises the path that used to spawn a
    // fresh `git cat-file` per lookup.
    try git.runCmd(io, alloc, tmp.dir, &.{ "git", "gc", "--quiet" });

    const repo = try git.Repo.open(alloc, tmp.dir, io);
    const head = try repo.resolve(io, alloc, "HEAD");

    var cf = try CatFile.init(io, alloc, tmp.dir);
    defer cf.deinit(io);

    const commit = switch (try cf.getObject(io, alloc, head)) {
        .commit => |c| c,
        else => return error.ExpectedCommit,
    };

    const tree = switch (try cf.getObject(io, alloc, commit.tree)) {
        .tree => |t| t,
        else => return error.ExpectedTree,
    };
    defer tree.deinit(alloc);

    var saw_file = false;
    var saw_dir = false;
    var blob_id: git.ID = undefined;
    for (tree.entries) |entry| {
        if (std.mem.eql(u8, entry.name, "hello.txt")) {
            saw_file = true;
            blob_id = entry.value;
            const blob = switch (try cf.getObject(io, alloc, entry.value)) {
                .blob => |b| b,
                else => return error.ExpectedBlob,
            };
            defer alloc.free(blob);
            try std.testing.expectEqualStrings("hello batch\n", blob);
        } else if (std.mem.eql(u8, entry.name, "sub")) {
            saw_dir = true;
        }
    }
    try std.testing.expect(saw_file);
    try std.testing.expect(saw_dir);

    try std.testing.expectError(error.ObjectNotFound, cf.getObject(io, alloc, .{ .sha1 = 0xdeadbeef }));

    // A miss consumes exactly its response line; the next request still works.
    const again = switch (try cf.getObject(io, alloc, head)) {
        .commit => |c| c,
        else => return error.ExpectedCommit,
    };
    try std.testing.expectEqual(commit.tree, again.tree);

    // Concurrent callers sharing the one process are serialized by its lock.
    var futures: [4]std.Io.Future(anyerror!void) = undefined;
    for (&futures) |*f| f.* = std.Io.async(io, fetchBlob, .{ &cf, io, alloc, blob_id });
    var first_err: ?anyerror = null;
    for (&futures) |*f| f.await(io) catch |err| {
        if (first_err == null) first_err = err;
    };
    if (first_err) |err| return err;
}

fn fetchBlob(cf: *CatFile, io: std.Io, alloc: std.mem.Allocator, id: git.ID) anyerror!void {
    for (0..8) |_| {
        const blob = switch (try cf.getObject(io, alloc, id)) {
            .blob => |b| b,
            else => return error.ExpectedBlob,
        };
        defer alloc.free(blob);
        if (!std.mem.eql(u8, blob, "hello batch\n")) return error.BadBlob;
    }
}
