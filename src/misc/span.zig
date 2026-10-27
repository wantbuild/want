const std = @import("std");

/// CompareFunc returns the type of a function that compares 2 Ts
pub fn CompareFunc(T: type) type {
    return fn (a: T, b: T) std.math.Order;
}

pub fn Span(comptime T: type, comptime cmp: *const CompareFunc(T)) type {
    return struct {
        pub const CompareFn = CompareFunc(T);
        pub const Bound = union(enum) {
            none,
            include: T,
            exclude: T,
        };
        beg: Bound = .none,
        end: Bound = .none,

        pub fn initGtLteq(beg: T, end: T) @This() {
            return .{
                .beg = .{ .include = beg },
                .end = .{ .exclude = end },
            };
        }

        pub fn initIncl(first: T, last: T) @This() {
            return .{
                .beg = .{ .include = first },
                .end = .{ .include = last },
            };
        }

        pub fn contains(self: @This(), x: T) bool {
            switch (self.beg) {
                .include => |v| if (cmp(x, v) == .lt) return false, // x < v
                .exclude => |v| if (cmp(v, x) != .lt) return false, // x <= v
                .none => {},
            }
            switch (self.end) {
                .include => |v| if (cmp(v, x) == .lt) return false, // x > v
                .exclude => |v| if (cmp(x, v) != .lt) return false, // x >= v
                .none => {},
            }
            return true;
        }

        pub fn spanIsBefore(self: @This(), x: T) bool {
            return switch (self.end) {
                .include => |v| cmp(v, x) == .lt, // whole span ends strictly below x
                .exclude => |v| cmp(x, v) != .lt, // upper edge at v, so v <= x suffices
                .none => false, // unbounded above
            };
        }

        pub fn spanIsAfter(self: @This(), x: T) bool {
            return switch (self.beg) {
                .include => |v| cmp(x, v) == .lt, // whole span starts strictly above x
                .exclude => |v| cmp(v, x) != .lt, // lower edge at v, so v >= x suffices
                .none => false, // unbounded below
            };
        }

        /// unit returns a Span that only contains the unit T
        pub fn unit(x: T) @This() {
            return .{
                .beg = .{ .include = x },
                .end = .{ .include = x },
            };
        }

        /// compare orders spans by the ranges they cover: `.lt` when every
        /// point of `a` comes before every point of `b`, `.gt` when every
        /// point of `b` comes before every point of `a`, and `.eq` when the
        /// two ranges overlap or touch.
        pub fn compare(a: @This(), b: @This()) std.math.Order {
            if (a.isBeforeBound(b.beg)) return .lt;
            if (b.isBeforeBound(a.beg)) return .gt;
            return .eq;
        }

        /// isBeforeBound reports whether every point of `self` comes before
        /// every point allowed by `bound`, another span's start.
        fn isBeforeBound(self: @This(), bound: Bound) bool {
            return switch (self.end) {
                .none => false, // unbounded above
                .include => |v| switch (bound) {
                    .none => false, // unbounded below
                    .include => |w| cmp(v, w) == .lt,
                    .exclude => |w| cmp(v, w) != .gt,
                },
                .exclude => |v| switch (bound) {
                    .none => false, // unbounded below
                    .include, .exclude => |w| cmp(v, w) != .gt,
                },
            };
        }
    };
}
