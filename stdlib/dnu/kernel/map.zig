//! map is a small deterministic ordered map for the kernel's internal tables.
//!
//! It is an AVL tree with parent pointers, so lookup, insert, and remove are
//! worst-case O(log n), and ordered traversal (first, last, predecessor,
//! successor, lowerBound, upperBound) needs no allocation and no stack. The
//! ordered library's BTreeMap is fine as a general-purpose container, but its
//! iterator allocates on the heap and it exposes no range search, which made
//! several kernel operations fall back to full-table scans. This map is the
//! kernel's private replacement for those tables.

const std = @import("std");

pub fn Map(
    comptime K: type,
    comptime V: type,
    comptime compare: fn (lhs: K, rhs: K) std.math.Order,
) type {
    return struct {
        const Self = @This();

        pub const Node = struct {
            key: K,
            value: V,
            left: ?*Node = null,
            right: ?*Node = null,
            parent: ?*Node = null,
            height: u16 = 1,
        };

        root: ?*Node = null,
        allocator: std.mem.Allocator,
        len: usize = 0,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            if (self.root) |r| freeSubtree(self.allocator, r);
            self.root = null;
            self.len = 0;
        }

        fn freeSubtree(a: std.mem.Allocator, node: *Node) void {
            if (node.left) |l| freeSubtree(a, l);
            if (node.right) |r| freeSubtree(a, r);
            a.destroy(node);
        }

        pub fn count(self: *const Self) usize {
            return self.len;
        }

        pub fn clear(self: *Self) void {
            if (self.root) |r| freeSubtree(self.allocator, r);
            self.root = null;
            self.len = 0;
        }

        pub fn get(self: *const Self, key: K) ?*const V {
            const n = self.find(key) orelse return null;
            return &n.value;
        }

        pub fn getPtr(self: *Self, key: K) ?*V {
            const n = self.find(key) orelse return null;
            return &n.value;
        }

        pub fn contains(self: *const Self, key: K) bool {
            return self.find(key) != null;
        }

        fn find(self: *const Self, key: K) ?*Node {
            var cur = self.root;
            while (cur) |n| {
                switch (compare(key, n.key)) {
                    .eq => return n,
                    .lt => cur = n.left,
                    .gt => cur = n.right,
                }
            }
            return null;
        }

        pub fn put(self: *Self, key: K, value: V) !void {
            if (self.find(key)) |existing| {
                existing.value = value;
                return;
            }
            const node = try self.allocator.create(Node);
            node.* = .{ .key = key, .value = value };
            errdefer self.allocator.destroy(node);

            var parent: ?*Node = null;
            var cur = self.root;
            var go_left = false;
            while (cur) |n| {
                parent = n;
                switch (compare(key, n.key)) {
                    .lt => {
                        go_left = true;
                        cur = n.left;
                    },
                    .gt => {
                        go_left = false;
                        cur = n.right;
                    },
                    .eq => unreachable,
                }
            }
            node.parent = parent;
            if (parent) |p| {
                if (go_left) p.left = node else p.right = node;
            } else {
                self.root = node;
            }
            self.len += 1;
            self.rebalanceUp(parent);
        }

        pub fn remove(self: *Self, key: K) ?V {
            const node = self.find(key) orelse return null;
            return self.removeNode(node);
        }

        fn removeNode(self: *Self, node: *Node) V {
            const removed_value = node.value;
            var target = node;
            if (target.left != null and target.right != null) {
                // Replace with the in-order successor, then unlink the
                // successor which has no left child.
                const succ = leftmost(target.right.?);
                target.key = succ.key;
                target.value = succ.value;
                target = succ;
            }
            const child = target.left orelse target.right;
            const parent = target.parent;
            if (child) |c| c.parent = parent;
            if (parent) |p| {
                if (p.left == target) p.left = child else p.right = child;
            } else {
                self.root = child;
            }
            self.allocator.destroy(target);
            self.len -= 1;
            self.rebalanceUp(parent);
            return removed_value;
        }

        fn height(node: ?*Node) u16 {
            return if (node) |n| n.height else 0;
        }

        fn update(node: *Node) void {
            const lh = height(node.left);
            const rh = height(node.right);
            node.height = 1 + @max(lh, rh);
        }

        fn balance(node: *Node) i32 {
            return @as(i32, height(node.left)) - @as(i32, height(node.right));
        }

        fn linkParent(self: *Self, old: *Node, replacement: *Node) void {
            const parent = old.parent;
            replacement.parent = parent;
            if (parent) |p| {
                if (p.left == old) p.left = replacement else p.right = replacement;
            } else {
                self.root = replacement;
            }
        }

        fn rotateLeft(self: *Self, x: *Node) *Node {
            const y = x.right.?;
            x.right = y.left;
            if (y.left) |b| b.parent = x;
            self.linkParent(x, y);
            y.left = x;
            x.parent = y;
            update(x);
            update(y);
            return y;
        }

        fn rotateRight(self: *Self, x: *Node) *Node {
            const y = x.left.?;
            x.left = y.right;
            if (y.right) |b| b.parent = x;
            self.linkParent(x, y);
            y.right = x;
            x.parent = y;
            update(x);
            update(y);
            return y;
        }

        fn rebalanceUp(self: *Self, start: ?*Node) void {
            var cur = start;
            while (cur) |n| {
                update(n);
                const bf = balance(n);
                var sub = n;
                if (bf > 1) {
                    const left = n.left.?;
                    if (balance(left) < 0) _ = self.rotateLeft(left);
                    sub = self.rotateRight(n);
                } else if (bf < -1) {
                    const right = n.right.?;
                    if (balance(right) > 0) _ = self.rotateRight(right);
                    sub = self.rotateLeft(n);
                }
                cur = sub.parent;
            }
        }

        fn leftmost(node: *Node) *Node {
            var cur = node;
            while (cur.left) |l| cur = l;
            return cur;
        }

        fn rightmost(node: *Node) *Node {
            var cur = node;
            while (cur.right) |r| cur = r;
            return cur;
        }

        pub fn firstNode(self: *const Self) ?*Node {
            const root = self.root orelse return null;
            return leftmost(root);
        }

        pub fn lastNode(self: *const Self) ?*Node {
            const root = self.root orelse return null;
            return rightmost(root);
        }

        pub fn nextNode(node: *Node) ?*Node {
            if (node.right) |r| return leftmost(r);
            var cur = node;
            while (cur.parent) |p| {
                if (p.left == cur) return p;
                cur = p;
            }
            return null;
        }

        pub fn prevNode(node: *Node) ?*Node {
            if (node.left) |l| return rightmost(l);
            var cur = node;
            while (cur.parent) |p| {
                if (p.right == cur) return p;
                cur = p;
            }
            return null;
        }

        /// lowerBound returns the first node with key >= `key`.
        pub fn lowerBound(self: *const Self, key: K) ?*Node {
            var result: ?*Node = null;
            var cur = self.root;
            while (cur) |n| {
                switch (compare(n.key, key)) {
                    .lt => cur = n.right,
                    .eq => return n,
                    .gt => {
                        result = n;
                        cur = n.left;
                    },
                }
            }
            return result;
        }

        /// upperBound returns the first node with key > `key`.
        pub fn upperBound(self: *const Self, key: K) ?*Node {
            var result: ?*Node = null;
            var cur = self.root;
            while (cur) |n| {
                switch (compare(n.key, key)) {
                    .gt => {
                        result = n;
                        cur = n.left;
                    },
                    .lt, .eq => cur = n.right,
                }
            }
            return result;
        }

        /// predecessor returns the last node with key < `key`.
        pub fn predecessor(self: *const Self, key: K) ?*Node {
            var result: ?*Node = null;
            var cur = self.root;
            while (cur) |n| {
                switch (compare(n.key, key)) {
                    .lt => {
                        result = n;
                        cur = n.right;
                    },
                    .gt, .eq => cur = n.left,
                }
            }
            return result;
        }
    };
}
