//! Package is the compilation unit for Spore.
const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const myccanon = @import("myccanon");

ns: myccanon.NS,
/// files describes the source files that produced this package, sorted by
/// name. Each file carries its newline byte offsets (ascending) so callers can
/// convert a byte offset in the source into a line number without the text.
files: []const File,

const This = @This();

/// File is one source file's metadata in a Package.
pub const File = struct {
    /// name must not contain any slashes.
    name: []const u8,
    /// newlines holds the 0-based byte offset of every `\n` in the file,
    /// sorted ascending.
    newlines: []const u32,
    /// contents is the file's source text.
    contents: []const u8,
};

/// deinit frees the owned file metadata of a Package. `allocator` must be the
/// allocator the Package's files were allocated from.
pub fn deinit(self: This, allocator: std.mem.Allocator) void {
    for (self.files) |f| {
        allocator.free(f.name);
        allocator.free(f.newlines);
        allocator.free(f.contents);
    }
    allocator.free(self.files);
}

/// clone deep-copies the Package's owned file metadata into `allocator` so
/// the result can outlive the Package/Session it came from.
pub fn clone(self: This, allocator: std.mem.Allocator) !This {
    const files = try allocator.alloc(File, self.files.len);
    var n: usize = 0;
    errdefer {
        for (files[0..n]) |f| {
            allocator.free(f.name);
            allocator.free(f.newlines);
            allocator.free(f.contents);
        }
        allocator.free(files);
    }
    for (self.files, 0..) |f, i| {
        const name = try allocator.dupe(u8, f.name);
        errdefer allocator.free(name);
        const newlines = try allocator.dupe(u32, f.newlines);
        errdefer allocator.free(newlines);
        const contents = try allocator.dupe(u8, f.contents);
        files[i] = .{ .name = name, .newlines = newlines, .contents = contents };
        n += 1;
    }
    return .{ .ns = self.ns, .files = files };
}

/// main loads the main entry (key = "") from the namespace
pub fn main(self: This, io: std.Io, alloc: std.mem.Allocator, s: stores.RO) !myc.AnyValue {
    const ret = try myccanon.nsGet(io, alloc, s, self.ns, "");
    return if (ret == null) error.NoMain else ret.?;
}

/// mainT loads the main entry, which must have type T.
pub fn mainT(self: This, comptime T: type, io: std.Io, alloc: std.mem.Allocator, s: stores.RO) !T {
    const av = try self.main(io, alloc, s);
    return av.unwrap(T, io, s);
}

pub fn hasMain(self: This, io: std.Io, alloc: std.mem.Allocator, s: stores.RO) !bool {
    return myccanon.nsExists(io, s, alloc, self.ns, "");
}
