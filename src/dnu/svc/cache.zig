//! cache keeps capabilities mounted in a space, dropping the least recently
//! used one first.
//!
//! A service that works on memory named by capabilities would otherwise mount
//! and unmount on every request: a mount is two pipe round trips and a
//! page-table walk over the range. The cache keeps a few mounts alive instead,
//! keyed by the token that names them, so a client that keeps using the same
//! buffer pays for the mount once.
//!
//! The mounts happen through the capability client the cache was given, so the
//! space they land in is that client's server's space: one cache serves one
//! space, and a token the cache accepts is one that server was willing to mount.
//!
//! This file is the type: `Cache` is the file struct itself, so importing
//! `cache.zig` yields the type directly.

const std = @import("std");
const cap = @import("cap.zig");

pub const Cache = @This();

/// Entry is one mounted capability.
const Entry = struct {
    tok: cap.Cap.Token = @splat(0),
    /// at is where the mount starts, len how many bytes the capability server
    /// said it covers.
    at: u64 = 0,
    len: u64 = 0,
    last_used: u64 = 0,
    used: bool = false,
};

/// Region is a mounted capability: `len` bytes at `at` in the client's space.
pub const Region = struct {
    at: u64,
    len: u64,
};

/// Config sizes the cache.
pub const Config = struct {
    /// entries is how many mounts stay alive at once.
    entries: usize = 4,
};

a: std.mem.Allocator,
/// client is the capability client the mounts go through. Its server must own
/// the space the mounts land in.
client: *cap.Client,
/// local is the identity capability `whoami` handed out, cached so a local
/// mount can name the server's own identity.
local: ?cap.Cap.Token = null,
entries: []Entry,
/// next is the address the next mount lands at. A cached mount is not thrown
/// away, so a new one needs an address nothing else uses; addresses only ever
/// grow, and the entries bound how many are in use at once.
next: u64,
tick: u64 = 0,
/// mounts counts the mount requests this cache made. It is instrumentation: a
/// test can tell a hit from a miss by watching it.
mounts: usize = 0,

/// init returns an empty cache that mounts at `base`. The entries are allocated
/// up front, so serving a request never allocates.
pub fn init(a: std.mem.Allocator, cap_client: *cap.Client, base: u64, config: Config) !Cache {
    const entries = try a.alloc(Entry, @max(config.entries, 1));
    @memset(entries, .{});
    return .{ .a = a, .client = cap_client, .local = null, .entries = entries, .next = base };
}

/// deinit unmounts everything still cached and releases the entry table.
pub fn deinit(self: *Cache, io: std.Io) void {
    for (self.entries) |*e| {
        if (e.used) self.drop(io, e);
    }
    self.a.free(self.entries);
    self.* = undefined;
}

/// get returns where the capability is mounted, mounting it if it is not cached
/// yet and evicting the least recently used entry to make room.
pub fn get(self: *Cache, io: std.Io, tok: cap.Cap.Token) !Region {
    self.tick += 1;

    if (self.find(tok)) |e| {
        e.last_used = self.tick;
        return .{ .at = e.at, .len = e.len };
    }

    const slot = self.victim();
    if (self.entries[slot].used) self.drop(io, &self.entries[slot]);

    // The mount is asked for at a fresh address, and it says how far it
    // reaches: a token the cache cannot read is still one it can place.
    const at = self.next;
    const local = try self.localIdentity(io);
    const len = try self.client.mount(io, local, .{ .start = @intCast(at), .log_size = 0 }, tok, std.math.maxInt(u64));
    self.mounts += 1;
    self.next += len;

    self.entries[slot] = .{
        .tok = tok,
        .at = at,
        .len = len,
        .last_used = self.tick,
        .used = true,
    };
    return .{ .at = at, .len = len };
}

/// release drops the entry for `tok`, if it has one.
pub fn release(self: *Cache, io: std.Io, tok: cap.Cap.Token) void {
    const e = self.find(tok) orelse return;
    self.drop(io, e);
}

/// cached is how many entries are in use.
pub fn cached(self: *const Cache) usize {
    var n: usize = 0;
    for (self.entries) |e| {
        if (e.used) n += 1;
    }
    return n;
}

fn find(self: *Cache, tok: cap.Cap.Token) ?*Entry {
    for (self.entries) |*e| {
        if (e.used and std.mem.eql(u8, &e.tok, &tok)) return e;
    }
    return null;
}

/// victim is the entry to replace: a free one if there is one, otherwise the
/// least recently used.
fn victim(self: *Cache) usize {
    var pick: usize = 0;
    for (self.entries, 0..) |e, i| {
        if (!e.used) return i;
        if (e.last_used < self.entries[pick].last_used) pick = i;
    }
    return pick;
}

/// drop unmounts one entry and clears it. A mount the space no longer has is
/// already gone, so the error is not interesting: the pages belong to whoever
/// granted them, and unmounting only drops this side of the mapping.
fn drop(self: *Cache, io: std.Io, e: *Entry) void {
    // The mount reply gave the byte length, so the entry can rebuild the
    // region the server needs to drop it.
    const local = self.localIdentity(io) catch {
        e.used = false;
        return;
    };
    const dst: cap.MemPrefix = .{
        .start = @intCast(e.at),
        .log_size = @intCast(std.math.log2_int(u64, e.len)),
    };
    self.client.unmount(io, local, dst) catch {};
    e.used = false;
}

/// localIdentity returns the cached identity capability, asking `whoami` once.
fn localIdentity(self: *Cache, io: std.Io) !cap.Cap.Token {
    if (self.local) |t| return t;
    const who = try self.client.whoami(io);
    self.local = who.cap;
    return self.local.?;
}
