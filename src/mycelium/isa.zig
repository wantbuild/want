pub const I0 = packed struct(u32) {
    op: enum(24) {},
};

pub const I1 = packed struct(u32) {
    op: enum(u8) {
        identity = 0,
    },
    args: [1]u24,
};

pub const I2 = packed struct(u32) {
    op: enum(16) {
        concat,
        slot,
        field,
        section,
    },
    args: [2]u8,
};

pub const I3 = packed struct(u32) {
    op: enum(u8) {
        proc,
    },
    args: [3]u8,
};

/// I is an instruction
pub const I = union(enum(u2)) {
    i0: I0,
    i1: I1,
    i2: I2,
    i3: I3,

    pub fn identity(x: u24) I {
        .{ .i1 = .{ .op = .identity, .args = .{x} } };
    }

    pub fn concat(l: u8, r: u8) I {
        .{
            .i2 = .{ .op = .concat },
            .args = .{ l, r },
        };
    }
};
