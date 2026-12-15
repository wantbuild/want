//! radix is the kernel's sparse radix table for u32 keys.
//!
//! It is a 4-level, 256-way sparse array. Lookup, insert, and deletion are
//! bounded by four array accesses, independent of the number of entries;
//! directory nodes are allocated only along live key paths and freed again
//! when their subtree becomes empty. It replaces a hash table where the key
//! domain is dense u32 identities, avoiding hash collisions, rehashing, and
//! tombstones while keeping worst-case lookup O(1).
//!
//! The table is not thread-safe; the kernel guards its instance with the
//! environment-table lock.

const std = @import("std");

pub fn RadixTable(comptime V: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        root: ?*Node = null,
        count_val: usize = 0,

        const width = 256;

        const Node = struct {
            data: union(enum) {
                branch: [width]?*Node,
                leaf: [width]?V,
            },
            used: u16 = 0,
        };

        pub fn init(a: std.mem.Allocator) Self {
            return .{ .allocator = a };
        }

        fn initNode(leaf: bool) Node {
            return .{ .data = if (leaf)
                .{ .leaf = @splat(null) }
            else
                .{ .branch = @splat(null) } };
        }

        pub fn count(self: *const Self) usize {
            return self.count_val;
        }

        pub fn get(self: *const Self, id: u32) ?V {
            if (id == 0) return null;
            var node = self.root orelse return null;
            var level: u2 = 3;
            while (true) {
                const idx: u8 = @truncate(id >> @intCast(@as(u32, level) * 8));
                if (level == 0) {
                    return switch (node.data) {
                        .leaf => |*vals| vals[idx],
                        else => null,
                    };
                }
                const next: ?*Node = switch (node.data) {
                    .branch => |*b| b[idx],
                    else => null,
                };
                node = next orelse return null;
                level -= 1;
            }
        }

        pub fn put(self: *Self, id: u32, value: V) !void {
            if (id == 0) return error.BadIdentity;
            if (self.get(id) != null) return error.BadIdentity;
            return self.putAssumeAbsent(id, value);
        }

        /// putAssumeAbsent inserts a key the caller guarantees is absent.
        pub fn putAssumeAbsent(self: *Self, id: u32, value: V) !void {
            if (id == 0) return error.BadIdentity;

            const Path = struct { parent: ?*Node, idx: u8, node: *Node };
            var created: [4]Path = undefined;
            var created_len: usize = 0;
            errdefer {
                var j = created_len;
                while (j > 0) {
                    j -= 1;
                    const c = created[j];
                    if (c.parent) |p| {
                        p.data.branch[c.idx] = null;
                        p.used -= 1;
                    } else {
                        self.root = null;
                    }
                    self.allocator.destroy(c.node);
                }
            }

            if (self.root == null) {
                const root = try self.allocator.create(Node);
                root.* = initNode(false);
                self.root = root;
                created[created_len] = .{ .parent = null, .idx = 0, .node = root };
                created_len += 1;
            }

            var node = self.root.?;
            var level: u2 = 3;
            while (level > 0) : (level -= 1) {
                const idx: u8 = @truncate(id >> @intCast(@as(u32, level) * 8));
                if (node.data.branch[idx] == null) {
                    const child = try self.allocator.create(Node);
                    child.* = initNode(level == 1);
                    node.data.branch[idx] = child;
                    node.used += 1;
                    created[created_len] = .{ .parent = node, .idx = idx, .node = child };
                    created_len += 1;
                }
                node = node.data.branch[idx].?;
            }

            const idx: u8 = @truncate(id);
            if (node.data.leaf[idx] != null) return error.BadIdentity;
            node.data.leaf[idx] = value;
            node.used += 1;
            self.count_val += 1;
        }

        pub fn remove(self: *Self, id: u32) ?V {
            if (id == 0 or self.root == null) return null;
            var nodes: [4]*Node = undefined;
            var idxs: [4]u8 = undefined;
            nodes[0] = self.root.?;
            var level: u2 = 3;
            var depth: usize = 0;
            while (true) {
                const idx: u8 = @truncate(id >> @intCast(@as(u32, level) * 8));
                idxs[depth] = idx;
                if (level == 0) break;
                const next = switch (nodes[depth].data) {
                    .branch => |*b| b[idx],
                    else => return null,
                };
                nodes[depth + 1] = next orelse return null;
                depth += 1;
                level -= 1;
            }
            const val = switch (nodes[3].data) {
                .leaf => |*vals| vals[idxs[3]],
                else => return null,
            } orelse return null;
            switch (nodes[3].data) {
                .leaf => |*vals| vals[idxs[3]] = null,
                else => unreachable,
            }
            nodes[3].used -= 1;
            self.count_val -= 1;

            // Prune empty leaf/branch nodes upward.
            var lvl: usize = 3;
            while (lvl > 0 and nodes[lvl].used == 0) {
                const parent = nodes[lvl - 1];
                parent.data.branch[idxs[lvl - 1]] = null;
                parent.used -= 1;
                self.allocator.destroy(nodes[lvl]);
                lvl -= 1;
            }
            if (self.root) |r| {
                if (r.used == 0) {
                    self.allocator.destroy(r);
                    self.root = null;
                }
            }
            return val;
        }

        pub fn deinit(self: *Self) void {
            if (self.root) |r| freeNode(self.allocator, r);
            self.root = null;
            self.count_val = 0;
        }

        fn freeNode(a: std.mem.Allocator, node: *Node) void {
            switch (node.data) {
                .branch => |*b| for (b) |child| {
                    if (child) |c| freeNode(a, c);
                },
                .leaf => {},
            }
            a.destroy(node);
        }

        pub fn forEach(self: *Self, ctx: anytype, comptime f: fn (@TypeOf(ctx), V) void) void {
            const root = self.root orelse return;
            visitNode(ctx, f, root);
        }

        fn visitNode(ctx: anytype, comptime f: fn (@TypeOf(ctx), V) void, node: *Node) void {
            switch (node.data) {
                .branch => |*b| for (b) |child| {
                    if (child) |c| visitNode(ctx, f, c);
                },
                .leaf => |*vals| for (vals) |maybe| {
                    if (maybe) |value| f(ctx, value);
                },
            }
        }
    };
}

test "RadixTable put, get, remove, and prune" {
    const testing = std.testing;
    var t = RadixTable(u32).init(testing.allocator);
    defer t.deinit();

    try t.put(1, 11);
    try t.put(256, 22);
    try t.put(0x8000_0001, 33);
    try testing.expectEqual(@as(usize, 3), t.count());
    try testing.expectEqual(@as(?u32, 11), t.get(1));
    try testing.expectEqual(@as(?u32, 22), t.get(256));
    try testing.expectEqual(@as(?u32, 33), t.get(0x8000_0001));
    try testing.expectEqual(@as(?u32, null), t.get(0));
    try testing.expectError(error.BadIdentity, t.put(1, 99));

    try testing.expectEqual(@as(?u32, 22), t.remove(256));
    try testing.expectEqual(@as(?u32, null), t.get(256));
    try testing.expectEqual(@as(?u32, 33), t.remove(0x8000_0001));
    try testing.expectEqual(@as(?u32, 11), t.remove(1));
    try testing.expectEqual(@as(usize, 0), t.count());
    try testing.expect(t.root == null);
}
