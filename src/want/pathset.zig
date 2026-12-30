//! PathSet is an expression referring to a set of paths.
//!
//! The simple cases (empty/all/unit/prefix/suffix) are the leaves of the
//! expression; AND and NOT compose them recursively. On the wire PathSet is a
//! mycelium Tree so its recursive cases can name themselves indirectly (NOT
//! through a Ref, AND through a List). The PathSetShape below is the annotated
//! union node of that Tree; its field order and names mirror
//! stdlib/build/paths/paths.sp.
const std = @import("std");
const stores = @import("stores");
const myc = @import("mycelium");
const zigcelium = @import("zigcelium");
const Path = @import("wantfs").Path;

pub const PathSet = union(enum) {
    empty,
    all,
    unit: Path,
    prefix: Path,
    suffix: Path,
    /// NOT is the complement of its child set (over all paths).
    NOT: *const PathSet,
    /// AND is the intersection of its children (an empty AND is all paths).
    AND: []const PathSet,

    /// parse interprets a path pattern (as a CLI argument spells one) as a
    /// PathSet:
    ///
    ///   "build/execs"  -> unit   "build/execs"  (exactly this path)
    ///   "build/*"      -> prefix "build/"       (every path under build/)
    ///   "*.pb.go"      -> suffix ".pb.go"       (every path ending .pb.go)
    ///   "*"            -> all                   (every path)
    ///
    /// A bare trailing slash is not special: "build/" is the unit path naming
    /// the directory itself. A wildcard in the middle of a pattern ("a*b") is
    /// not expressible as one PathSet and is rejected with
    /// error.UnsupportedPattern. The returned set owns its path part: release
    /// it with destroy/deinit.
    pub fn parse(alloc: std.mem.Allocator, pattern: []const u8) !PathSet {
        if (pattern.len == 0) return error.EmptyPattern;
        const star = std.mem.indexOfScalar(u8, pattern, '*') orelse
            return .{ .unit = try alloc.dupe(u8, pattern) };
        if (std.mem.indexOfScalarPos(u8, pattern, star + 1, '*') != null) return error.TooManyWildcards;
        if (pattern.len == 1) return .all;
        // A trailing wildcard makes the pattern a prefix of everything before
        // it; a leading wildcard makes it a suffix of everything after it.
        if (star == pattern.len - 1) return .{ .prefix = try alloc.dupe(u8, pattern[0..star]) };
        if (star == 0) return .{ .suffix = try alloc.dupe(u8, pattern[1..]) };
        return error.UnsupportedPattern;
    }

    /// contains returns true if the PathSet contains the Path
    pub fn contains(self: PathSet, x: Path) bool {
        return switch (self) {
            .empty => false,
            .all => true,
            .unit => |p| std.mem.eql(u8, p, x),
            .prefix => |p| x.len >= p.len and std.mem.startsWith(u8, x, p),
            .suffix => |p| x.len >= p.len and std.mem.endsWith(u8, x, p),
            .NOT => |child| !child.contains(x),
            .AND => |children| {
                for (children) |child| {
                    if (!child.contains(x)) return false;
                }
                return true;
            },
        };
    }

    /// isAll reports whether the set is provably every path.
    pub fn isAll(self: PathSet) bool {
        return switch (self) {
            .all => true,
            .empty => false,
            .unit, .prefix, .suffix => false,
            .NOT => |child| child.isEmpty(),
            .AND => |children| {
                for (children) |child| {
                    if (!child.isAll()) return false;
                }
                return true;
            },
        };
    }

    /// isEmpty reports whether the set is provably empty.
    pub fn isEmpty(self: PathSet) bool {
        return switch (self) {
            .empty => true,
            .all => false,
            .unit, .prefix, .suffix => false,
            .NOT => |child| child.isAll(),
            .AND => |children| {
                for (children) |child| {
                    if (child.isEmpty()) return true;
                }
                return false;
            },
        };
    }

    /// intersects conservatively reports whether some path could be contained
    /// in both sets. A true may over-approximate, a false is exact.
    pub fn intersects(self: PathSet, other: PathSet) bool {
        if (self.isEmpty() or other.isEmpty()) return false;
        if (self.isAll() or other.isAll()) return true;
        return switch (self) {
            .empty => false,
            .all => true,
            .unit => |p| other.contains(p),
            .prefix, .suffix => switch (other) {
                .unit => |p| self.contains(p),
                .NOT => |child| !subsetOf(self, child.*),
                .AND => |children| blk: {
                    for (children) |child| {
                        if (!self.intersects(child)) break :blk false;
                    }
                    break :blk true;
                },
                else => specIntersects(self, other),
            },
            .NOT => |child| !subsetOf(other, child.*),
            .AND => |children| blk: {
                for (children) |child| {
                    if (!child.intersects(other)) break :blk false;
                }
                break :blk true;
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
                .unit => |p| a.contains(p),
                .prefix => std.mem.startsWith(u8, as, bs) or std.mem.startsWith(u8, bs, as),
                // Any prefix and suffix can be combined into one path.
                .suffix => true,
                else => false,
            },
            .suffix => switch (b) {
                .unit => |p| a.contains(p),
                .prefix => true,
                .suffix => std.mem.endsWith(u8, as, bs) or std.mem.endsWith(u8, bs, as),
                else => false,
            },
            else => false,
        };
    }

    /// subsetOf conservatively reports whether every path in `sub` is also in
    /// `sup`. A true is exact; a false may be unknown.
    fn subsetOf(sub: PathSet, sup: PathSet) bool {
        if (sub.isEmpty()) return true;
        if (sup.isAll()) return true;
        if (sup.isEmpty()) return false;
        if (sub == .unit) return sup.contains(sub.unit);
        if (sup == .AND) {
            for (sup.AND) |child| {
                if (!subsetOf(sub, child)) return false;
            }
            return true;
        }
        if (sup == .NOT) {
            // sub <= !x iff sub and x are disjoint.
            return !sub.intersects(sup.NOT.*);
        }
        return switch (sub) {
            .empty => true,
            .all => false,
            .unit => unreachable,
            .prefix => |p| switch (sup) {
                .prefix => |q| std.mem.startsWith(u8, p, q),
                .suffix => |s| s.len == 0,
                else => false,
            },
            .suffix => |s| switch (sup) {
                .suffix => |t| std.mem.endsWith(u8, s, t),
                .prefix => |p| p.len == 0,
                else => false,
            },
            .NOT => |child| switch (sup) {
                .NOT => |other| subsetOf(other.*, child.*),
                else => false,
            },
            .AND => |children| blk: {
                for (children) |child| {
                    if (subsetOf(child, sup)) break :blk true;
                }
                break :blk false;
            },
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
            .NOT => |child| {
                var c = @constCast(child);
                c.destroy(alloc);
                alloc.destroy(c);
            },
            .AND => |children| {
                for (@constCast(children)) |*child| child.destroy(alloc);
                alloc.free(children);
            },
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
            .NOT => |child| blk: {
                const out = try alloc.create(PathSet);
                errdefer alloc.destroy(out);
                out.* = try child.clone(alloc);
                break :blk .{ .NOT = out };
            },
            .AND => |children| blk: {
                var out = try alloc.alloc(PathSet, children.len);

                var i: usize = 0;
                errdefer {
                    var j: usize = 0;
                    while (j < i) : (j += 1) out[j].destroy(alloc);
                    alloc.free(out);
                }
                for (children) |child| {
                    out[i] = try child.clone(alloc);
                    i += 1;
                }
                break :blk .{ .AND = out };
            },
        };
    }

    pub const myceliumWire = PathSetWire;

    pub fn myceliumMarshal(self: PathSet, io: std.Io, wo: stores.WO) anyerror!PathSetWire {
        return marshalPathSet(self, io, std.heap.smp_allocator, wo);
    }

    pub fn myceliumUnmarshal(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, wire: PathSetWire) anyerror!PathSet {
        return unmarshalPathSet(alloc, io, ro, wire);
    }
};

/// PathSetRef is the recursive edge used by NOT: a Ref to the enclosing
/// PathSet Tree.
const PathSetRef = myc.SelfRef();

/// PathSetShape is the Tree node of PathSet: the annotated union with its
/// recursive edges expressed through SelfRef (NOT behind a Ref, AND behind a
/// List of Refs). Its field names and order mirror
/// stdlib/build/paths/paths.sp's Set.
const PathSetShape = union(enum) {
    empty,
    all,
    unit: []const u8,
    prefix: []const u8,
    suffix: []const u8,
    not: PathSetRef,
    @"and": []const PathSetRef,
};

const pathset_shape_marshaller: zigcelium.Marshaller = .{};
const PathSetWire = myc.Tree(pathset_shape_marshaller.typeOfMarshal(PathSetShape));

fn marshalPathSet(self: PathSet, io: std.Io, alloc: std.mem.Allocator, wo: stores.WO) anyerror!PathSetWire {
    const shape: PathSetShape = switch (self) {
        .empty => .empty,
        .all => .all,
        .unit => |p| .{ .unit = p },
        .prefix => |p| .{ .prefix = p },
        .suffix => |p| .{ .suffix = p },
        .NOT => |child| blk: {
            const w = try marshalPathSet(child.*, io, alloc, wo);
            const ref = try myc.post(PathSetWire, io, wo, w);
            break :blk .{ .not = .{ .cid = ref.cid } };
        },
        .AND => |children| blk: {
            const refs = try alloc.alloc(PathSetRef, children.len);
            errdefer alloc.free(refs);
            for (children, 0..) |child, i| {
                const w = try marshalPathSet(child, io, alloc, wo);
                const ref = try myc.post(PathSetWire, io, wo, w);
                refs[i] = .{ .cid = ref.cid };
            }
            break :blk .{ .@"and" = refs };
        },
    };
    const node = try pathset_shape_marshaller.marshal(PathSetShape, io, wo, shape);
    return .{ .node = node };
}

fn unmarshalPathSet(alloc: std.mem.Allocator, io: std.Io, ro: stores.RO, wire: PathSetWire) anyerror!PathSet {
    const shape = try pathset_shape_marshaller.unmarshal(PathSetShape, alloc, io, ro, wire.node);
    return switch (shape) {
        .empty => .empty,
        .all => .all,
        .unit => |p| .{ .unit = p },
        .prefix => |p| .{ .prefix = p },
        .suffix => |p| .{ .suffix = p },
        .not => |ref| blk: {
            const child_wire = try myc.load(PathSetWire, io, ro, .{ .cid = ref.cid });
            const out = try alloc.create(PathSet);
            errdefer alloc.destroy(out);
            out.* = try unmarshalPathSet(alloc, io, ro, child_wire);
            break :blk .{ .NOT = out };
        },
        .@"and" => |refs| blk: {
            defer alloc.free(refs);
            const out = try alloc.alloc(PathSet, refs.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |*child| child.destroy(alloc);
                alloc.free(out);
            }
            for (refs, 0..) |ref, i| {
                const w = try myc.load(PathSetWire, io, ro, .{ .cid = ref.cid });
                out[i] = try unmarshalPathSet(alloc, io, ro, w);
                done = i + 1;
            }
            break :blk .{ .AND = out };
        },
    };
}
