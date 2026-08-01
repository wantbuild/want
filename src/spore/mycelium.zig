const std = @import("std");

pub const CID = [32]u8;

pub const Ref = struct {
    cid: CID,
};

pub const Product = []Value;
pub const List = []Value;
pub const String = []const u8;

pub const Type = SporeType;
pub const SumType = []const Type;
pub const ProductType = []const Type;

pub const ListType = struct {
    element: *const Type,

    pub fn supersets(self: ListType, other: Type) bool {
        return switch (other) {
            .List => |other_list| supersetsImpl(self.element.*, other_list.element.*),
            else => false,
        };
    }

    pub fn contains(self: ListType, value: Value) bool {
        return switch (value) {
            .List => |values| {
                for (values) |elem| {
                    if (!containsImpl(self.element.*, elem)) return false;
                }
                return true;
            },
            else => false,
        };
    }
};

pub const RefType = struct {
    element: *const Type,

    pub fn supersets(self: RefType, other: Type) bool {
        return switch (other) {
            .Ref => |other_ref| supersetsImpl(self.element.*, other_ref.element.*),
            else => false,
        };
    }

    pub fn contains(self: RefType, value: Value) bool {
        _ = self;
        return switch (value) {
            .Ref => true,
            else => false,
        };
    }
};

pub const ProcType = struct {
    input: *const Type,
    output: *const Type,

    pub fn supersets(self: ProcType, other: Type) bool {
        return switch (other) {
            .Proc => |other_proc| {
                return supersetsImpl(self.input.*, other_proc.input.*) and
                    supersetsImpl(self.output.*, other_proc.output.*);
            },
            else => false,
        };
    }

    pub fn contains(self: ProcType, value: Value) bool {
        return switch (value) {
            .Proc => |proc| {
                return self.supersets(.{ .Proc = proc._type });
            },
            else => false,
        };
    }
};

pub const PortType = struct {
    req: *const Type,
    resp: *const Type,

    pub fn supersets(self: PortType, other: Type) bool {
        return switch (other) {
            .Port => |other_port| {
                return supersetsImpl(self.req.*, other_port.req.*) and
                    supersetsImpl(self.resp.*, other_port.resp.*);
            },
            else => false,
        };
    }

    pub fn contains(self: PortType, value: Value) bool {
        return switch (value) {
            .Port => |port| self.supersets(.{ .Port = port.type }),
            else => false,
        };
    }
};

pub const SporeType = union(enum) {
    Ref: RefType,
    String,
    List: ListType,
    Port: PortType,
    Product: ProductType,
    Sum: SumType,
    Proc: ProcType,

    pub fn supersets(self: Type, other: Type) bool {
        return supersetsImpl(self, other);
    }

    pub fn contains(self: Type, value: Value) bool {
        return containsImpl(self, value);
    }
};

pub const Proc = struct {
    cid: CID,
    data: *anyopaque,
    @"fn": ProcFunc,
    _type: ProcType,
};

pub const ProcFunc = *const fn (data: *anyopaque, vm: *anyopaque, product: Product) anyerror!Value;

pub const PortFunc = *const fn (data: *anyopaque, vm: *anyopaque, value: Value) anyerror!Value;

pub const Port = struct {
    data: *anyopaque,
    func: PortFunc,
    type: PortType,
};

pub const Sum = struct {
    data: *Value,
    tag: u32,
};

pub const Value = union(enum) {
    Ref: Ref,
    String: String,
    List: List,
    Port: Port,
    Product: Product,
    Sum: Sum,
    Proc: Proc,

    pub fn @"type"(self: Value) Type {
        return switch (self) {
            .Ref => unknown_ref_type,
            .String => .String,
            .List => unknown_list_type,
            .Port => |port| .{ .Port = port.type },
            .Product => unknown_product_type,
            .Sum => unknown_sum_type,
            .Proc => |proc| .{ .Proc = proc._type },
        };
    }

    pub fn equals(self: Value, other: Value) bool {
        return equalsImpl(self, other);
    }
};

pub fn equals(a: Value, b: Value) bool {
    return equalsImpl(a, b);
}

pub fn supersets(a: Type, b: Type) bool {
    return supersetsImpl(a, b);
}

pub fn contains(ty: Type, value: Value) bool {
    return containsImpl(ty, value);
}

fn equalsImpl(a: Value, b: Value) bool {
    return switch (a) {
        .Ref => |left| switch (b) {
            .Ref => |right| std.mem.eql(u8, left.cid[0..], right.cid[0..]),
            else => false,
        },
        .String => |left| switch (b) {
            .String => |right| std.mem.eql(u8, left, right),
            else => false,
        },
        .List => |left| switch (b) {
            .List => |right| equalsValueSlice(left, right),
            else => false,
        },
        .Port => |left| switch (b) {
            .Port => |right| left.func == right.func and left.data == right.data,
            else => false,
        },
        .Product => |left| switch (b) {
            .Product => |right| equalsValueSlice(left, right),
            else => false,
        },
        .Sum => |left| switch (b) {
            .Sum => |right| left.tag == right.tag and equalsImpl(left.data.*, right.data.*),
            else => false,
        },
        .Proc => |left| switch (b) {
            .Proc => |right| {
                return std.mem.eql(u8, left.cid[0..], right.cid[0..]) and
                    left.data == right.data and
                    left.@"fn" == right.@"fn" and
                    supersetsImpl(.{ .Proc = left._type }, .{ .Proc = right._type }) and
                    supersetsImpl(.{ .Proc = right._type }, .{ .Proc = left._type });
            },
            else => false,
        },
    };
}

fn supersetsImpl(a: Type, b: Type) bool {
    return switch (a) {
        .Ref => |ref_ty| ref_ty.supersets(b),
        .String => switch (b) {
            .String => true,
            else => false,
        },
        .List => |list_ty| list_ty.supersets(b),
        .Port => |port_ty| port_ty.supersets(b),
        .Product => |product_ty| productTypeSupersets(product_ty, b),
        .Sum => |sum_ty| sumTypeSupersets(sum_ty, b),
        .Proc => |proc_ty| proc_ty.supersets(b),
    };
}

fn containsImpl(ty: Type, value: Value) bool {
    return switch (ty) {
        .Ref => |ref_ty| ref_ty.contains(value),
        .String => switch (value) {
            .String => true,
            else => false,
        },
        .List => |list_ty| list_ty.contains(value),
        .Port => |port_ty| port_ty.contains(value),
        .Product => |product_ty| productTypeContains(product_ty, value),
        .Sum => |sum_ty| sumTypeContains(sum_ty, value),
        .Proc => |proc_ty| proc_ty.contains(value),
    };
}

fn equalsValueSlice(left: []const Value, right: []const Value) bool {
    if (left.len != right.len) return false;
    for (left, right) |l, r| {
        if (!equalsImpl(l, r)) return false;
    }
    return true;
}

fn productTypeSupersets(self: ProductType, other: Type) bool {
    return switch (other) {
        .Product => |other_product| {
            if (self.len != other_product.len) return false;
            for (self, other_product) |self_ty, other_ty| {
                if (!supersetsImpl(self_ty, other_ty)) return false;
            }
            return true;
        },
        else => false,
    };
}

fn productTypeContains(self: ProductType, value: Value) bool {
    return switch (value) {
        .Product => |values| {
            if (self.len != values.len) return false;
            for (self, values) |ty, elem| {
                if (!containsImpl(ty, elem)) return false;
            }
            return true;
        },
        else => false,
    };
}

fn sumTypeSupersets(self: SumType, other: Type) bool {
    return switch (other) {
        .Sum => |other_sum| {
            for (other_sum) |other_member| {
                var found = false;
                for (self) |self_member| {
                    if (supersetsImpl(self_member, other_member)) {
                        found = true;
                        break;
                    }
                }
                if (!found) return false;
            }
            return true;
        },
        else => {
            for (self) |member| {
                if (supersetsImpl(member, other)) return true;
            }
            return false;
        },
    };
}

fn sumTypeContains(self: SumType, value: Value) bool {
    for (self) |member| {
        if (containsImpl(member, value)) return true;
    }
    return false;
}

const unknown_sum_members: [0]Type = .{};
const unknown_sum_type: Type = .{ .Sum = unknown_sum_members[0..] };
const unknown_ref_type: Type = .{ .Ref = .{ .element = &unknown_sum_type } };
const unknown_list_type: Type = .{ .List = .{ .element = &unknown_sum_type } };
const unknown_product_members: [0]Type = .{};
const unknown_product_type: Type = .{ .Product = unknown_product_members[0..] };
