//! Zig bindings for the SQLite session extension.
//!
//! This is a thin, hand-written layer over the C API. It starts with the
//! create / attach / changeset / apply core; every other session function is
//! reachable directly as `sqlite.c.sqlite3session_*` (shipped by the same
//! translate-c module) and can be wrapped here as needed.
//!
//! The session extension must be compiled in: build.zig passes
//! -DSQLITE_ENABLE_SESSION and -DSQLITE_ENABLE_PREUPDATE_HOOK, and
//! c/zig-sqlite.h defines the same macros for the `c` module.
const std = @import("std");
const mem = std.mem;

const c = @import("c.zig").c;
const errors = @import("errors.zig");
const sqlite = @import("sqlite.zig");

pub const Error = errors.Error;
pub const errorFromResultCode = errors.errorFromResultCode;

/// A change-tracking session over a database connection.
pub const Session = struct {
    handle: *c.sqlite3_session,

    pub const InitError = Error;

    /// Create a session on `db`. `db_name` is normally "main".
    pub fn init(db: *const sqlite.Db, db_name: [:0]const u8) InitError!Session {
        var handle: ?*c.sqlite3_session = null;
        const rc = c.sqlite3session_create(db.db, db_name.ptr, &handle);
        if (rc != c.SQLITE_OK) return errorFromResultCode(rc);
        return .{ .handle = handle orelse return error.SQLiteMisuse };
    }

    /// Delete the session. Must run before the database handle is closed.
    pub fn deinit(self: *Session) void {
        c.sqlite3session_delete(self.handle);
    }

    /// Attach a table. `null` attaches every table.
    pub fn attach(self: *Session, table: ?[:0]const u8) Error!void {
        const rc = c.sqlite3session_attach(self.handle, if (table) |t| t.ptr else null);
        if (rc != c.SQLITE_OK) return errorFromResultCode(rc);
    }

    /// Return the changeset accumulated so far, copied into `allocator`.
    pub fn changeset(self: *Session, allocator: mem.Allocator) (Error || mem.Allocator.Error)![]u8 {
        return self.collect(allocator, c.sqlite3session_changeset);
    }

    /// Like `changeset`, but produces a patchset.
    pub fn patchset(self: *Session, allocator: mem.Allocator) (Error || mem.Allocator.Error)![]u8 {
        return self.collect(allocator, c.sqlite3session_patchset);
    }

    fn collect(
        self: *Session,
        allocator: mem.Allocator,
        comptime f: anytype,
    ) (Error || mem.Allocator.Error)![]u8 {
        var n: c_int = 0;
        var buf: ?*anyopaque = null;
        const rc = f(self.handle, &n, &buf);
        if (rc != c.SQLITE_OK) return errorFromResultCode(rc);
        defer c.sqlite3_free(buf);
        const len: usize = @intCast(n);
        const out = try allocator.alloc(u8, len);
        if (len != 0) @memcpy(out, @as([*]const u8, @ptrCast(buf.?))[0..len]);
        return out;
    }
};

/// The kind of conflict passed to a conflict handler.
pub const ConflictType = enum(c_int) {
    data = c.SQLITE_CHANGESET_DATA,
    not_found = c.SQLITE_CHANGESET_NOTFOUND,
    conflict = c.SQLITE_CHANGESET_CONFLICT,
    constraint = c.SQLITE_CHANGESET_CONSTRAINT,
    foreign_key = c.SQLITE_CHANGESET_FOREIGN_KEY,
    _,
};

/// What a conflict handler asks apply() to do.
pub const ConflictAction = enum(c_int) {
    omit = c.SQLITE_CHANGESET_OMIT,
    replace = c.SQLITE_CHANGESET_REPLACE,
    abort = c.SQLITE_CHANGESET_ABORT,
};

/// Callbacks and context for `apply`. Both callbacks may be null; a null
/// conflict handler aborts on the first conflict.
pub const ApplyOptions = struct {
    context: ?*anyopaque = null,
    filter: ?*const fn (?*anyopaque, [*c]const u8) callconv(.c) c_int = null,
    conflict: ?*const fn (?*anyopaque, c_int, ?*c.sqlite3_changeset_iter) callconv(.c) c_int = null,
};

/// Apply a changeset (or patchset) to `db`.
pub fn apply(db: *const sqlite.Db, changeset: []const u8, options: ApplyOptions) Error!void {
    const rc = c.sqlite3changeset_apply(
        db.db,
        @intCast(changeset.len),
        @ptrCast(@constCast(changeset.ptr)),
        options.filter,
        options.conflict orelse abortOnConflict,
        options.context,
    );
    if (rc != c.SQLITE_OK) return errorFromResultCode(rc);
}

fn abortOnConflict(_: ?*anyopaque, _: c_int, _: ?*c.sqlite3_changeset_iter) callconv(.c) c_int {
    return @intFromEnum(ConflictAction.abort);
}

test "session create/attach/changeset/apply" {
    const testing = std.testing;

    var src = try sqlite.Db.init(.{
        .mode = .Memory,
        .open_flags = .{ .write = true, .create = true },
    });
    defer src.deinit();
    try src.exec("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT)", .{}, .{});

    var session = try Session.init(&src, "main");
    defer session.deinit();
    try session.attach("t");

    try src.exec("INSERT INTO t(a, b) VALUES(1, 'hello')", .{}, .{});

    const changeset = try session.changeset(testing.allocator);
    defer testing.allocator.free(changeset);
    try testing.expect(changeset.len > 0);

    var dst = try sqlite.Db.init(.{
        .mode = .Memory,
        .open_flags = .{ .write = true, .create = true },
    });
    defer dst.deinit();
    try dst.exec("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT)", .{}, .{});

    try apply(&dst, changeset, .{});

    const count = try dst.one(i64, "SELECT COUNT(*) FROM t", .{}, .{});
    try testing.expectEqual(@as(?i64, 1), count);
}
