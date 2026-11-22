//! Package is the compilation unit for Spore.
const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const myccanon = @import("myccanon");
const wantfs = @import("wantfs");
const zigcelium = @import("zigcelium");
const spore = @import("root.zig");

ns: myccanon.NS,
/// files is a List of the source files that were used to produce this package.
/// it must be sorted. The list is marshalled into the store so the Package
/// stays non-owning, like `ns`.
files: myc.List(zigcelium.typeOfMarshal(SourceFile)),

const This = @This();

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

pub const SourceFile = struct {
    /// name must not contain any slashes.
    name: []const u8,
    // contents: spore.AST,
};
