const std = @import("std");

pub fn Span(comptime T: type, comptime cmp: *const fn (a: T, b: T) std.math.Order) type {
    return struct {
        pub const Bound = union(enum) {
            none,
            include: T,
            exclude: T,
        };
        beg: Bound = .none,
        end: Bound = .none,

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
    };
}
