//! PathSet is an expression referring to a set of paths.
const std = @import("std");
const Path = @import("wantfs").Path;

pub const PathSet = union(enum) {
    empty,
    all,
    unit: Path,
    prefix: Path,
    suffix: Path,
    //NOT: *const PathSet,
    //AND: []const PathSet,
    //OR: []const PathSet,

    // contains returns true if the PathSet contains the Path
    pub fn contains(self: PathSet, x: Path) bool {
        return switch (self) {
            .empty => false,
            .all => true,
            .unit => |p| std.mem.eql(u8, p, x),
            .prefix => |p| x.len >= p.len and std.mem.startsWith(u8, x, p),
            .suffix => |p| x.len >= p.len and std.mem.endsWith(u8, x, p),
            // .NOT => |child| !child.contains(x),
            // .AND => |children| {
            //     for (children) |child| {
            //         if (!child.contains(x)) return false;
            //     }
            //     return true;
            // },
            // .OR => |children| {
            //     for (children) |child| {
            //         if (child.contains(x)) return true;
            //     }
            //     return false;
            // },
        };
    }

    /// intersects conservatively reports whether some path could be contained
    /// in both sets. Two unit/prefix/suffix specs intersect when they could
    /// share a path: two prefixes when one is a prefix of the other, two
    /// suffixes when one is a suffix of the other, and a unit intersects a
    /// prefix/suffix it matches. `empty` intersects nothing; `all` intersects
    /// every set except `empty`.
    pub fn intersects(self: PathSet, other: PathSet) bool {
        return switch (self) {
            .empty => false,
            .all => switch (other) {
                .empty => false,
                else => true,
            },
            else => switch (other) {
                .empty => false,
                .all => true,
                else => specIntersects(self, other),
            },
        };
    }

    /// specIntersects checks two unit/prefix/suffix specs for a possible
    /// shared path.
    fn specIntersects(a: PathSet, b: PathSet) bool {
        const as: Path = switch (a) {
            .unit, .prefix, .suffix => |p| p,
            else => return false,
        };
        const bs: Path = switch (b) {
            .unit, .prefix, .suffix => |p| p,
            else => return false,
        };
        return switch (a) {
            .unit => b.contains(as),
            .prefix => switch (b) {
                .prefix => std.mem.startsWith(u8, as, bs) or std.mem.startsWith(u8, bs, as),
                else => b.contains(as),
            },
            .suffix => switch (b) {
                .suffix => std.mem.endsWith(u8, as, bs) or std.mem.endsWith(u8, bs, as),
                else => b.contains(as),
            },
            else => false,
        };
    }

    // destroy recursively frees the PathSet memory from allocator.
    // Depending on how the PathSet was allocated, you may never need to call this.
    pub fn destroy(self: *PathSet, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .empty, .all => {},
            .unit => |p| alloc.free(p),
            .prefix => |p| alloc.free(p),
            .suffix => |p| alloc.free(p),
            // .NOT => |child| {
            //     @constCast(child).deinit(alloc);
            //     alloc.destroy(child);
            // },
            // .AND => |children| {
            //     for (children) |*child| @constCast(child).deinit(alloc);
            //     alloc.free(children);
            // },
            // .OR => |children| {
            //     for (children) |*child| @constCast(child).deinit(alloc);
            //     alloc.free(children);
            // },
        }
    }

    pub fn deinit(self: *PathSet, alloc: std.mem.Allocator) void {
        self.destroy(alloc);
    }

    pub fn destory(self: *PathSet, alloc: std.mem.Allocator) void {
        self.destroy(alloc);
    }

    pub fn clone(self: PathSet, alloc: std.mem.Allocator) !PathSet {
        return switch (self) {
            .empty => .empty,
            .all => .all,
            .unit => |p| .{ .unit = try alloc.dupe(u8, p) },
            .prefix => |p| .{ .prefix = try alloc.dupe(u8, p) },
            .suffix => |p| .{ .suffix = try alloc.dupe(u8, p) },
            // .NOT => |child| blk: {
            //     const out = try alloc.create(PathSet);
            //     errdefer alloc.destroy(out);
            //     out.* = try child.clone(alloc);
            //     break :blk .{ .NOT = out };
            // },
            // .AND => |children| blk: {
            //     var out = try alloc.alloc(PathSet, children.len);
            //     errdefer alloc.free(out);

            //     var i: usize = 0;
            //     errdefer {
            //         var j: usize = 0;
            //         while (j < i) : (j += 1) out[j].destroy(alloc);
            //         alloc.free(out);
            //     }
            //     for (children) |child| {
            //         out[i] = try child.clone(alloc);
            //         i += 1;
            //     }
            //     break :blk .{ .AND = out };
            // },
            // .OR => |children| blk: {
            //     var out = try alloc.alloc(PathSet, children.len);
            //     errdefer alloc.free(out);

            //     var i: usize = 0;
            //     errdefer {
            //         var j: usize = 0;
            //         while (j < i) : (j += 1) out[j].destroy(alloc);
            //         alloc.free(out);
            //     }
            //     for (children) |child| {
            //         out[i] = try child.clone(alloc);
            //         i += 1;
            //     }
            //     break :blk .{ .OR = out };
            // },
        };
    }
};
