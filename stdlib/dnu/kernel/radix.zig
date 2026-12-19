//! radix is a general-purpose sparse radix table for unsigned integer keys.
//!
//! It is a page-sized, `fanout`-way sparse array. Lookup, insert, and deletion
//! are bounded by `levels` array accesses, independent of the number of
//! entries; directory nodes are allocated only along live key paths and freed
//! again when their subtree becomes empty.
//!
//! Every node is exactly one `extern struct` of `fanout` machine words, so it
//! is one page in every build mode, with no hidden union tag to pad it out. The
//! traversal level says whether a node is a branch (each slot is a child
//! pointer) or a leaf (each slot is an encoded value); a zero slot means empty,
//! so the zero bit pattern of `V` is reserved. That makes a node a bare page an
//! allocator serving whole pages -- including one backed by caller-provided
//! memory -- can hand out without waste, and a page-granular free list or bitmap
//! can track it.
//!
//! The table is not thread-safe; the caller guards it.

const std = @import("std");

/// page_bytes is the size every node occupies: one page.
pub const page_bytes = 4096;

pub fn RadixTable(comptime K: type, comptime V: type) type {
    const key_info = @typeInfo(K);
    if (key_info != .int or key_info.int.signedness != .unsigned)
        @compileError("RadixTable key must be an unsigned integer, got " ++ @typeName(K));
    comptime {
        if (@sizeOf(V) > @sizeOf(usize))
            @compileError("RadixTable value " ++ @typeName(V) ++ " must fit in one machine word");
    }

    // fanout is how many slots a node holds and shift is the bits each level
    // consumes, so a node is exactly one page of machine words.
    const fanout = page_bytes / @sizeOf(usize);
    const shift: comptime_int = std.math.log2_int(usize, fanout);
    const key_bits: comptime_int = @bitSizeOf(K);
    const levels: comptime_int = (key_bits + shift - 1) / shift;

    return struct {
        const Self = @This();

        /// Node is one page-sized radix node: `fanout` machine words. A slot is
        /// a child pointer on a branch and an encoded value on a leaf; zero is
        /// empty.
        pub const Node = extern struct {
            slots: [fanout]usize,
        };

        comptime {
            if (@sizeOf(Node) != page_bytes)
                @compileError("RadixTable node is not exactly one page");
        }

        allocator: std.mem.Allocator,
        root: ?*Node = null,
        count_val: usize = 0,

        pub fn init(a: std.mem.Allocator) Self {
            return .{ .allocator = a };
        }

        /// count is how many keys the table holds.
        pub fn count(self: *const Self) usize {
            return self.count_val;
        }

        /// index is the slot `id` selects at `level`.
        inline fn index(id: K, level: usize) usize {
            const s: std.math.Log2Int(K) = @intCast(shift * level);
            return @intCast((id >> s) & (fanout - 1));
        }

        inline fn encode(v: V) usize {
            return switch (@typeInfo(V)) {
                .pointer => @intFromPtr(v),
                .int => @intCast(v),
                else => @bitCast(v),
            };
        }

        inline fn decode(bits: usize) V {
            return switch (@typeInfo(V)) {
                .pointer => @ptrFromInt(bits),
                .int => @intCast(bits),
                else => @bitCast(bits),
            };
        }

        fn empty() Node {
            return .{ .slots = @splat(0) };
        }

        /// get returns the value stored under `id`, or null.
        pub fn get(self: *const Self, id: K) ?V {
            var node = self.root orelse return null;
            var level: usize = levels - 1;
            while (level > 0) : (level -= 1) {
                const bits = node.slots[index(id, level)];
                if (bits == 0) return null;
                node = @ptrFromInt(bits);
            }
            const bits = node.slots[index(id, 0)];
            return if (bits == 0) null else decode(bits);
        }

        /// put inserts `id`, failing if it is already present or the value
        /// encodes to the reserved empty pattern (zero).
        pub fn put(self: *Self, id: K, value: V) !void {
            if (self.get(id) != null) return error.BadIdentity;
            return self.putAssumeAbsent(id, value);
        }

        /// putAssumeAbsent inserts a key the caller guarantees is absent.
        pub fn putAssumeAbsent(self: *Self, id: K, value: V) !void {
            const bits = encode(value);
            if (bits == 0) return error.EmptyValue;

            const Path = struct { parent: ?*Node, idx: usize, node: *Node };
            var created: [levels]Path = undefined;
            var created_len: usize = 0;
            errdefer {
                var j = created_len;
                while (j > 0) {
                    j -= 1;
                    const c = created[j];
                    if (c.parent) |p| {
                        p.slots[c.idx] = 0;
                    } else {
                        self.root = null;
                    }
                    self.allocator.destroy(c.node);
                }
            }

            if (self.root == null) {
                const root = try self.allocator.create(Node);
                root.* = empty();
                self.root = root;
                created[created_len] = .{ .parent = null, .idx = 0, .node = root };
                created_len += 1;
            }

            var node = self.root.?;
            var level: usize = levels - 1;
            while (level > 0) : (level -= 1) {
                const idx = index(id, level);
                if (node.slots[idx] == 0) {
                    const child = try self.allocator.create(Node);
                    child.* = empty();
                    node.slots[idx] = @intFromPtr(child);
                    created[created_len] = .{ .parent = node, .idx = idx, .node = child };
                    created_len += 1;
                }
                node = @ptrFromInt(node.slots[idx]);
            }

            const leaf_idx = index(id, 0);
            if (node.slots[leaf_idx] != 0) return error.BadIdentity;
            node.slots[leaf_idx] = bits;
            self.count_val += 1;
        }

        /// remove deletes `id` and returns its value, pruning empty nodes.
        pub fn remove(self: *Self, id: K) ?V {
            if (self.root == null) return null;
            var nodes: [levels]*Node = undefined;
            var idxs: [levels]usize = undefined;
            nodes[0] = self.root.?;
            var level: usize = levels - 1;
            var depth: usize = 0;
            while (true) {
                idxs[depth] = index(id, level);
                if (level == 0) break;
                const bits = nodes[depth].slots[idxs[depth]];
                if (bits == 0) return null;
                nodes[depth + 1] = @ptrFromInt(bits);
                depth += 1;
                level -= 1;
            }

            const leaf_idx = idxs[levels - 1];
            const bits = nodes[levels - 1].slots[leaf_idx];
            if (bits == 0) return null;
            nodes[levels - 1].slots[leaf_idx] = 0;
            self.count_val -= 1;

            // Prune empty nodes upward.
            var lvl: usize = levels - 1;
            while (lvl > 0 and isEmpty(nodes[lvl])) {
                const parent = nodes[lvl - 1];
                parent.slots[idxs[lvl - 1]] = 0;
                self.allocator.destroy(nodes[lvl]);
                lvl -= 1;
            }
            if (isEmpty(nodes[0])) {
                self.allocator.destroy(nodes[0]);
                self.root = null;
            }
            return decode(bits);
        }

        fn isEmpty(node: *const Node) bool {
            for (node.slots) |slot| if (slot != 0) return false;
            return true;
        }

        /// deinit frees every node.
        pub fn deinit(self: *Self) void {
            if (self.root) |r| freeNode(self.allocator, r, levels - 1);
            self.root = null;
            self.count_val = 0;
        }

        fn freeNode(a: std.mem.Allocator, node: *Node, level: usize) void {
            if (level > 0) {
                for (node.slots) |slot| if (slot != 0) freeNode(a, @ptrFromInt(slot), level - 1);
            }
            a.destroy(node);
        }

        /// forEach visits every value. The order is the key order of the radix.
        pub fn forEach(self: *Self, ctx: anytype, comptime f: fn (@TypeOf(ctx), V) void) void {
            if (self.root) |root| visitNode(ctx, f, root, levels - 1);
        }

        fn visitNode(ctx: anytype, comptime f: fn (@TypeOf(ctx), V) void, node: *Node, level: usize) void {
            if (level == 0) {
                for (node.slots) |slot| if (slot != 0) f(ctx, decode(slot));
            } else {
                for (node.slots) |slot| if (slot != 0) visitNode(ctx, f, @ptrFromInt(slot), level - 1);
            }
        }
    };
}

test "RadixTable put, get, remove, and prune" {
    const testing = std.testing;
    var t = RadixTable(u32, u32).init(testing.allocator);
    defer t.deinit();

    try t.put(0, 5);
    try t.put(1, 11);
    try t.put(256, 22);
    try t.put(0x8000_0001, 33);
    try testing.expectEqual(@as(usize, 4), t.count());
    try testing.expectEqual(@as(?u32, 5), t.get(0));
    try testing.expectEqual(@as(?u32, 11), t.get(1));
    try testing.expectEqual(@as(?u32, 22), t.get(256));
    try testing.expectEqual(@as(?u32, 33), t.get(0x8000_0001));
    try testing.expectError(error.BadIdentity, t.put(1, 99));

    try testing.expectEqual(@as(?u32, 22), t.remove(256));
    try testing.expectEqual(@as(?u32, null), t.get(256));
    try testing.expectEqual(@as(?u32, 33), t.remove(0x8000_0001));
    try testing.expectEqual(@as(?u32, 11), t.remove(1));
    try testing.expectEqual(@as(?u32, 5), t.remove(0));
    try testing.expectEqual(@as(usize, 0), t.count());
    try testing.expect(t.root == null);
}

test "RadixTable 64-bit keys" {
    const testing = std.testing;
    var t = RadixTable(u64, u64).init(testing.allocator);
    defer t.deinit();

    try t.put(0xdead_beef_0000_1000, 1);
    try t.put(0xdead_beef_0000_2000, 2);
    try t.put(0x1, 3);
    try testing.expectEqual(@as(?u64, 1), t.get(0xdead_beef_0000_1000));
    try testing.expectEqual(@as(?u64, 2), t.get(0xdead_beef_0000_2000));
    try testing.expectEqual(@as(?u64, 3), t.get(0x1));
    try testing.expectEqual(@as(usize, 3), t.count());
    try testing.expectEqual(@as(?u64, 1), t.remove(0xdead_beef_0000_1000));
    try testing.expectEqual(@as(?u64, null), t.get(0xdead_beef_0000_1000));
}
