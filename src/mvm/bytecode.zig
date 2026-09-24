const std = @import("std");
const myc = @import("mycelium");
const vm_types = @import("vm_typechecker.zig");
const stores = @import("stores");

pub const Op = enum(u8) {
    JMP,
    JMP_FALSE,
    JMP_TRUE,
    MUX2,
    ROOT,
    SELF,
    INPUT,
    DATA,
    ZERO,
    ONE,
    SIZE_TYPE,
    BITARRAY_LITERAL,
    SIZE_LITERAL,
    UNCRAFT,
    POST,
    POST_RUN,
    LOAD,
    LIST_CONCAT,
    EVAL,
    PANIC,
    CONCAT,
    SLOT,
    FIELD,
    WHICH,
    APPLY,
    INTERACT,
    ANYVALUE_UNWRAP,
    ANYTYPE_UNWRAP,
    LIST_SLOT,
    LIST_APPEND,
    EQ,
    MUX,
    PROC,
    SECTION,
    LIST_SECTION,
    ARRAY_SLICE,
    LIST_SLICE,
    SET_SLOT,
    SET_FIELD,
    MAKE_SUM,
    MAKE_ANYTYPE,
    MAKE_ANYVALUE,
};

pub const Loc = enum(u1) { inl, intern };

pub const Arg = struct {
    reg: u32 = 0,
    loc: Loc = .inl,
};

pub const Instruction = struct {
    op: Op,
    node_idx: u32,
    dest_reg: u32,
    dest_loc: Loc,
    arg0: Arg = .{ .reg = 0, .loc = .inl },
    arg1: Arg = .{ .reg = 0, .loc = .inl },
    arg2: Arg = .{ .reg = 0, .loc = .inl },
    /// aux/aux2 are op-specific compile-time hints derived from the
    /// analyzed node types.
    aux: u32 = 0,
    aux2: u32 = 0,
    /// aux_type is the type of the value this instruction carries as an
    /// AnyValue/cell (POST, PANIC, APPLY, INTERACT, list data). It is null for
    /// instructions that carry no such value; readers use auxType().
    aux_type: ?myc.AnyType = null,
    field_sizes: []const u32 = &.{},
    is_sum: bool = false,
    /// callee_ctx is the ProgCtx a nested APPLY/EVAL compiles its callee
    /// with: the callee value's own Proc{in, out} (or Lazy{out}) type.
    callee_ctx: ?myc.ProgCtx = null,

    /// auxType returns the instruction's carried value type, or an error if the
    /// instruction does not carry one.
    pub fn auxType(self: Instruction) !myc.AnyType {
        return self.aux_type orelse error.MissingAuxType;
    }
};

pub const BytecodeProg = struct {
    instructions: []Instruction,
    num_locals: u32,
    out_reg: u32,
    out_loc: Loc,
    out_byte_len: usize,
    out_type: myc.AnyType,
    /// out_from_callee is true when the program's final node is an APPLY, so
    /// the result register was last written by a callee frame's return. Only
    /// then does the live callee's declared out type describe the result;
    /// otherwise the static out_type (which accounts for any ops that follow
    /// the last apply, e.g. UNCRAFT, FIELD, LIST_SLOT) is authoritative.
    out_from_callee: bool,
    /// infos are the per-node analysis results from mycelium.analyze — the
    /// source of truth for node types (and conds/known_at/effects). They are
    /// owned by the VM's arena, which outlives the cached BytecodeProg.
    infos: []const myc.NodeInfo = &.{},
    allocator: std.mem.Allocator,

    pub fn deinit(self: *BytecodeProg) void {
        for (self.instructions) |inst| {
            if (inst.field_sizes.len > 0) {
                self.allocator.free(inst.field_sizes);
            }
        }
        self.allocator.free(self.instructions);
    }
};

const Cond = struct {
    gate: u32,
    expected: bool,
};

fn readU32(data: []const u8) u32 {
    if (data.len >= 4) return std.mem.readInt(u32, data[0..4], .little);
    var x: u32 = 0;
    @memcpy(std.mem.asBytes(&x)[0..data.len], data);
    return x;
}

const StaticIndex = struct {
    value: u32,
    bits: u32,
};

fn staticIndexBits(prog: vm_types.Prog, type_checker: *vm_types.VM, abs: usize) ?StaticIndex {
    const node = prog.nodes[abs];
    return switch (node) {
        .i0 => |inst| switch (inst.class) {
            .SPECIAL => switch (inst.payload.special) {
                .ZERO => .{ .value = 0, .bits = 1 },
                .ONE => .{ .value = 1, .bits = 1 },
                .DATA => blk: {
                    var buf: [stores.MAX_BLOB_SIZE]u8 = undefined;
                    if (type_checker.loadData(prog.data.ref.cid, &buf) catch null) |data| {
                        break :blk .{ .value = readU32(data), .bits = 32 };
                    }
                    break :blk null;
                },
                else => null,
            },
            .BITARRAY_LITERAL => .{
                .value = myc.bitArrayData(inst.payload.bitarray),
                .bits = myc.bitArrayLen(inst.payload.bitarray),
            },
            .SIZE_LITERAL => .{ .value = inst.payload.size_literal, .bits = 32 },
            _ => null,
        },
        .i1 => |inst| switch (inst.op) {
            .IDENTITY => staticIndexBits(prog, type_checker, abs - 1 - inst.arg0),
            else => null,
        },
        .i2 => |inst| switch (inst.op) {
            .CONCAT => blk: {
                const a = staticIndexBits(prog, type_checker, abs - 1 - inst.arg0) orelse return null;
                const b = staticIndexBits(prog, type_checker, abs - 1 - inst.arg1) orelse return null;
                if (a.bits + b.bits > 32) return null;
                const shift: u5 = @intCast(a.bits);
                break :blk .{ .value = a.value | (b.value << shift), .bits = a.bits + b.bits };
            },
            else => null,
        },
        else => null,
    };
}

fn getIndexConst(prog: vm_types.Prog, type_checker: *vm_types.VM, abs: usize) ?u32 {
    const idx = staticIndexBits(prog, type_checker, abs) orelse return null;
    return idx.value;
}

pub fn compile(
    allocator: std.mem.Allocator,
    prog: vm_types.Prog,
    type_checker: *vm_types.VM,
    infos: []const myc.NodeInfo,
) !BytecodeProg {
    const N = prog.nodes.len;
    if (N == 0) {
        return BytecodeProg{
            .instructions = &.{},
            .num_locals = 0,
            .out_reg = 0,
            .out_loc = .inl,
            .out_byte_len = 0,
            .out_type = prog.data._type,
            .out_from_callee = false,
            .allocator = allocator,
        };
    }

    var aliases = try allocator.alloc(u32, N);
    defer allocator.free(aliases);
    for (0..N) |i| aliases[i] = @intCast(i);

    // Compute node aliases: CRAFT, IDENTITY, COND, COND_NOT
    for (prog.nodes, 0..) |node, i| {
        const ui: u32 = @intCast(i);
        switch (node) {
            .i1 => |inst| switch (inst.op) {
                .IDENTITY => {
                    aliases[ui] = aliases[ui - 1 - inst.arg0];
                },
                else => {},
            },
            .i2 => |inst| switch (inst.op) {
                .CRAFT => {
                    aliases[ui] = aliases[ui - 1 - inst.arg1];
                },
                .COND, .COND_NOT => {
                    aliases[ui] = aliases[ui - 1 - inst.arg1];
                },
                else => {},
            },
            else => {},
        }
    }

    // Node types come from mycelium.analyze — the source of truth. Sizes
    // are derived from those types, not recomputed from execution.
    const types = try allocator.alloc(myc.DynType, N);
    defer allocator.free(types);
    const sizes = try allocator.alloc(usize, N);
    defer allocator.free(sizes);

    for (infos, 0..) |ni, i| {
        types[i] = ni.type_;
        sizes[i] = ni.type_.sizeOf(type_checker.io, type_checker.arena.allocator(), type_checker.reader()) catch 32;
    }

    const locs = try allocator.alloc(Loc, N);
    defer allocator.free(locs);
    for (0..N) |i| {
        locs[i] = if (sizes[i] <= 32) .inl else .intern;
    }

    // Backward pass to compute conditions guarding each node
    var guards = try allocator.alloc(std.ArrayListUnmanaged(Cond), N);
    defer {
        for (guards) |*g_list| g_list.deinit(allocator);
        allocator.free(guards);
    }
    for (0..N) |k| guards[k] = .empty;

    var i = N;
    while (i > 0) {
        i -= 1;
        const ui: u32 = @intCast(i);
        const node = prog.nodes[ui];
        switch (node) {
            .i2 => |inst| switch (inst.op) {
                .COND => {
                    const g = aliases[ui - 1 - inst.arg0];
                    const x = aliases[ui - 1 - inst.arg1];
                    try guards[x].append(allocator, Cond{ .gate = g, .expected = true });
                    for (guards[ui].items) |c| {
                        try guards[x].append(allocator, c);
                    }
                },
                .COND_NOT => {
                    const g = aliases[ui - 1 - inst.arg0];
                    const x = aliases[ui - 1 - inst.arg1];
                    try guards[x].append(allocator, Cond{ .gate = g, .expected = false });
                    for (guards[ui].items) |c| {
                        try guards[x].append(allocator, c);
                    }
                },
                .UNITE => {
                    const a0 = aliases[ui - 1 - inst.arg0];
                    const a1 = aliases[ui - 1 - inst.arg1];
                    for (guards[ui].items) |c| {
                        try guards[a0].append(allocator, c);
                        try guards[a1].append(allocator, c);
                    }
                },
                else => {},
            },
            else => {},
        }
    }

    // Topological Scheduling with Control Dependencies
    // Build adjacency list: adj[u] contains all nodes that must execute AFTER u.
    // Data edges: arg -> user
    // Control edges: gate -> x (for COND / COND_NOT)
    const in_degree = try allocator.alloc(u32, N);
    defer allocator.free(in_degree);
    @memset(in_degree, 0);

    var adj = try allocator.alloc(std.ArrayListUnmanaged(u32), N);
    defer {
        for (adj) |*list| list.deinit(allocator);
        allocator.free(adj);
    }
    for (0..N) |k| adj[k] = .empty;

    for (prog.nodes, 0..) |node, idx| {
        const ui: u32 = @intCast(idx);
        switch (node) {
            .i1 => |inst| {
                const a0: u32 = ui - 1 - inst.arg0;
                try adj[a0].append(allocator, ui);
                in_degree[ui] += 1;
            },
            .i2 => |inst| {
                const a0: u32 = ui - 1 - inst.arg0;
                const a1: u32 = ui - 1 - inst.arg1;
                try adj[a0].append(allocator, ui);
                try adj[a1].append(allocator, ui);
                in_degree[ui] += 2;

                // Add control edge: gate must run before the gated arm x!
                if (inst.op == .COND or inst.op == .COND_NOT) {
                    const g = aliases[a0];
                    const x = aliases[a1];
                    if (g != x) {
                        try adj[g].append(allocator, x);
                        in_degree[x] += 1;
                    }
                }
            },
            .i3 => |inst| {
                const a0: u32 = ui - 1 - inst.arg0;
                const a1: u32 = ui - 1 - inst.arg1;
                const a2: u32 = ui - 1 - inst.arg2;
                try adj[a0].append(allocator, ui);
                try adj[a1].append(allocator, ui);
                try adj[a2].append(allocator, ui);
                in_degree[ui] += 3;
            },
            .i0 => {},
        }
    }

    // Queue nodes with in-degree 0
    var ready_queue: std.ArrayListUnmanaged(u32) = .empty;
    defer ready_queue.deinit(allocator);

    for (0..N) |k| {
        if (in_degree[k] == 0) {
            try ready_queue.append(allocator, @intCast(k));
        }
    }

    var scheduled_order: std.ArrayListUnmanaged(u32) = .empty;
    defer scheduled_order.deinit(allocator);

    var q_head: usize = 0;
    while (q_head < ready_queue.items.len) {
        const u = ready_queue.items[q_head];
        q_head += 1;
        try scheduled_order.append(allocator, u);

        for (adj[u].items) |v| {
            in_degree[v] -= 1;
            if (in_degree[v] == 0) {
                try ready_queue.append(allocator, v);
            }
        }
    }

    // If cycle detected (shouldn't happen), fallback to natural order 0..N-1
    const order = if (scheduled_order.items.len == N)
        scheduled_order.items
    else blk: {
        var nat = try allocator.alloc(u32, N);
        for (0..N) |k| nat[k] = @intCast(k);
        break :blk nat;
    };
    defer if (scheduled_order.items.len != N) allocator.free(order);

    var instructions: std.ArrayListUnmanaged(Instruction) = .empty;
    defer instructions.deinit(allocator);

    for (order) |ui| {
        if (aliases[ui] != ui) continue;
        const node = prog.nodes[ui];

        var jmp_indices: std.ArrayListUnmanaged(usize) = .empty;
        defer jmp_indices.deinit(allocator);

        // Only guard effectful nodes (APPLY, EVAL, ASK)
        const is_effectful = switch (node) {
            .i1 => |inst| inst.op == .EVAL,
            .i2 => |inst| inst.op == .APPLY or inst.op == .ASK,
            else => false,
        };

        if (is_effectful) {
            for (guards[ui].items) |c| {
                const jmp_op: Op = if (c.expected) .JMP_FALSE else .JMP_TRUE;
                try instructions.append(allocator, Instruction{
                    .op = jmp_op,
                    .node_idx = ui,
                    .dest_reg = c.gate,
                    .dest_loc = .inl,
                    .aux = 0,
                });
                try jmp_indices.append(allocator, instructions.items.len - 1);
            }
        }

        var inst_out = Instruction{
            .op = .JMP,
            .node_idx = ui,
            .dest_reg = ui,
            .dest_loc = locs[ui],
        };

        switch (node) {
            .i0 => |inst| switch (inst.class) {
                .SPECIAL => switch (inst.payload.special) {
                    .ROOT => inst_out.op = .ROOT,
                    .SELF => inst_out.op = .SELF,
                    .INPUT => inst_out.op = .INPUT,
                    .DATA => inst_out.op = .DATA,
                    .ZERO => inst_out.op = .ZERO,
                    .ONE => inst_out.op = .ONE,
                    .SIZE_TYPE => inst_out.op = .SIZE_TYPE,
                    _ => unreachable,
                },
                .BITARRAY_LITERAL => {
                    inst_out.op = .BITARRAY_LITERAL;
                    inst_out.aux = myc.bitArrayData(inst.payload.bitarray);
                    inst_out.aux2 = myc.bitArrayLen(inst.payload.bitarray);
                },
                .SIZE_LITERAL => {
                    inst_out.op = .SIZE_LITERAL;
                    inst_out.aux = inst.payload.size_literal;
                },
                _ => unreachable,
            },
            .i1 => |inst| {
                const a0 = aliases[ui - 1 - inst.arg0];
                inst_out.op = switch (inst.op) {
                    .IDENTITY => unreachable,
                    .UNCRAFT => .UNCRAFT,
                    .POST => .POST,
                    .POST_RUN => .POST_RUN,
                    .LOAD => .LOAD,
                    .LIST_CONCAT => .LIST_CONCAT,
                    .EVAL => .EVAL,
                    .PANIC => .PANIC,
                    .WHICH => .WHICH,
                };
                inst_out.arg0 = .{ .reg = a0, .loc = locs[a0] };
                if (inst.op == .POST or inst.op == .POST_RUN) {
                    // The posted blob's salt derives from the posted value's
                    // own type (values.storeKey); record it so the runtime
                    // POST can key the hash. The raw node's analyze type is
                    // used (not the aliased one): a CRAFT arg aliases to its
                    // value here, whose type is the packed composite, while
                    // the craft's analyze type names the crafted shape the
                    // readers key on. For POST_RUN the recorded type is the
                    // Array[T, n] operand; the runtime derives the Run key
                    // from its element type.
                    inst_out.aux_type = type_checker.anyType(types[ui - 1 - inst.arg0]) catch try type_checker.anyType(.{ .opaque_ = .{} });
                }
                if (inst.op == .PANIC) {
                    inst_out.aux_type = type_checker.anyType(types[a0]) catch try type_checker.anyType(.{ .opaque_ = .{} });
                }
                if (inst.op == .LIST_CONCAT) {
                    // The data blob holds the inner lists' elements: its salt
                    // keys off the innermost element type. The raw operand
                    // node's analyze type is used (not the aliased one): the
                    // operand is a CRAFT whose value aliases to the packed
                    // composite, while the craft's analyze type names the
                    // Array[List[T], 2] whose element exposes T. Fall back to
                    // Opaque only when the operand's type does not expose a
                    // list element.
                    inst_out.aux_type = type_checker.anyType(.{ .opaque_ = .{} }) catch null;
                    const operand_ty = types[ui - 1 - inst.arg0];
                    if (operand_ty == .array) {
                        if (type_checker.heapType(operand_ty.array.elem)) |m| {
                            var lmt = m;
                            defer lmt.deinit();
                            switch (lmt.x) {
                                .list => |l| inst_out.aux_type = l.elem,
                                else => {},
                            }
                        } else |_| {}
                    }
                }
                if (inst.op == .EVAL) {
                    inst_out.callee_ctx = .{ .lazy = types[a0].lazy };
                }
                if (inst.op == .WHICH) {
                    switch (types[a0]) {
                        .sum => |cases| {
                            const tag_b: u32 = if (cases.len <= 1) @as(u32, 0) else @as(u32, std.math.log2_int_ceil(usize, cases.len));
                            var max_bits: usize = 0;
                            for (cases) |c| {
                                const c_sz = type_checker.bitSizeType(c) catch 0;
                                max_bits = @max(max_bits, c_sz);
                            }
                            inst_out.aux = @intCast(max_bits);
                            inst_out.aux2 = tag_b;
                        },
                        else => {},
                    }
                }
            },
            .i2 => |inst| {
                const a0 = aliases[ui - 1 - inst.arg0];
                const a1 = aliases[ui - 1 - inst.arg1];
                if (inst.op == .UNITE) {
                    inst_out.op = .MUX2;
                    const c0_abs = ui - 1 - inst.arg0;
                    const c0_node = prog.nodes[c0_abs];
                    const c1_abs = ui - 1 - inst.arg1;
                    const c1_node = prog.nodes[c1_abs];

                    var gate: u32 = 0;
                    var c0_is_true = true;
                    if (c0_node == .i2 and (c0_node.i2.op == .COND or c0_node.i2.op == .COND_NOT)) {
                        gate = aliases[c0_abs - 1 - c0_node.i2.arg0];
                        c0_is_true = (c0_node.i2.op == .COND);
                    } else if (c1_node == .i2 and (c1_node.i2.op == .COND or c1_node.i2.op == .COND_NOT)) {
                        gate = aliases[c1_abs - 1 - c1_node.i2.arg0];
                        c0_is_true = (c1_node.i2.op == .COND_NOT);
                    } else if (guards[a0].items.len > 0) {
                        gate = guards[a0].items[0].gate;
                        c0_is_true = guards[a0].items[0].expected;
                    }

                    inst_out.arg0 = .{ .reg = gate, .loc = .inl };
                    if (c0_is_true) {
                        inst_out.arg1 = .{ .reg = a0, .loc = locs[a0] };
                        inst_out.arg2 = .{ .reg = a1, .loc = locs[a1] };
                    } else {
                        inst_out.arg1 = .{ .reg = a1, .loc = locs[a1] };
                        inst_out.arg2 = .{ .reg = a0, .loc = locs[a0] };
                    }
                } else if (inst.op == .CRAFT or inst.op == .COND or inst.op == .COND_NOT) {
                    unreachable;
                } else {
                    inst_out.op = switch (inst.op) {
                        .CONCAT => .CONCAT,
                        .SLOT => .SLOT,
                        .FIELD => .FIELD,
                        .APPLY => .APPLY,
                        // ASK is the port request-response op: it compiles
                        // to the bytecode INTERACT op.
                        .ASK => .INTERACT,
                        .ANYVALUE_UNWRAP => .ANYVALUE_UNWRAP,
                        .ANYTYPE_UNWRAP => .ANYTYPE_UNWRAP,
                        .MAKE_ANYTYPE => .MAKE_ANYTYPE,
                        .LIST_SLOT => .LIST_SLOT,
                        .LIST_APPEND => .LIST_APPEND,
                        .EQ => .EQ,
                        .MUX => .MUX,
                        else => unreachable,
                    };
                    inst_out.arg0 = .{ .reg = a0, .loc = locs[a0] };
                    inst_out.arg1 = .{ .reg = a1, .loc = locs[a1] };
                    if (inst.op == .SLOT) {
                        switch (types[a0]) {
                            .array => |a| inst_out.aux = @intCast(type_checker.bitSizeType(a.elem) catch 0),
                            else => {},
                        }
                    } else if (inst.op == .LIST_SLOT) {
                        switch (types[a0]) {
                            .list => |l| inst_out.aux = @intCast(type_checker.bitSizeType(l.elem) catch 0),
                            else => {},
                        }
                    } else if (inst.op == .LIST_APPEND) {
                        switch (types[a0]) {
                            .list => |l| inst_out.aux_type = l.elem,
                            else => {},
                        }
                    } else if (inst.op == .MUX) {
                        switch (types[a0]) {
                            .array => |a| inst_out.aux = @intCast(type_checker.bitSizeType(a.elem) catch 0),
                            else => {},
                        }
                    } else if (inst.op == .FIELD) {
                        const prod_ty = types[a0];
                        const static_idx = getIndexConst(prog, type_checker, ui - 1 - inst.arg1);
                        switch (prod_ty) {
                            .product => |fields| {
                                const fs = try allocator.alloc(u32, fields.len);
                                for (fields, 0..) |f, k| {
                                    fs[k] = @intCast(type_checker.bitSizeType(f) catch 0);
                                }
                                inst_out.field_sizes = fs;
                                if (static_idx) |field_idx| {
                                    var bit_offset: usize = 0;
                                    for (0..field_idx) |k| {
                                        bit_offset += fs[k];
                                    }
                                    inst_out.aux = @intCast(bit_offset);
                                    if (field_idx < fields.len) {
                                        inst_out.aux2 = fs[field_idx];
                                    }
                                }
                            },
                            .sum => |cases| {
                                inst_out.is_sum = true;
                                const tag_b: u32 = if (cases.len <= 1) @as(u32, 0) else @as(u32, std.math.log2_int_ceil(usize, cases.len));
                                var max_bits: usize = 0;
                                const fs = try allocator.alloc(u32, cases.len);
                                for (cases, 0..) |c, k| {
                                    const c_sz = type_checker.bitSizeType(c) catch 0;
                                    fs[k] = @intCast(c_sz);
                                    max_bits = @max(max_bits, c_sz);
                                }
                                inst_out.field_sizes = fs;
                                inst_out.aux = @intCast(max_bits);
                                inst_out.aux2 = tag_b;
                            },
                            else => {},
                        }
                    } else if (inst.op == .EQ) {
                        inst_out.aux = @intCast(sizes[a0]);
                    } else if (inst.op == .CONCAT) {
                        inst_out.aux = @intCast(sizes[a0]);
                        inst_out.aux2 = @intCast(sizes[a1]);
                    } else if (inst.op == .ANYVALUE_UNWRAP) {
                        // arg0 is the compile-time type node.
                        inst_out.aux_type = type_checker.anyType(types[a0]) catch try type_checker.anyType(.{ .opaque_ = .{} });
                    } else if (inst.op == .ANYTYPE_UNWRAP) {
                        // arg0 is the compile-time type node.
                        inst_out.aux_type = type_checker.anyType(types[a0]) catch try type_checker.anyType(.{ .opaque_ = .{} });
                    } else if (inst.op == .APPLY or inst.op == .ASK) {
                        const raw_a1 = ui - 1 - inst.arg1;
                        inst_out.aux_type = type_checker.anyType(types[raw_a1]) catch try type_checker.anyType(.{ .opaque_ = .{} });
                        // The callee's own Proc{in, out} type (from the
                        // analyzed arg0 node) compiles the callee with.
                        if (inst.op == .APPLY) {
                            inst_out.callee_ctx = .{ .proc = types[a0].proc };
                        }
                        // The ASK result's static type is the port's sensor.
                        // When that sensor is AnyValue, the host's response
                        // AnyValue is itself the value: the VM must place the
                        // whole cell (not its ref'd payload) in the result
                        // register.
                        if (inst.op == .ASK) {
                            inst_out.aux2 = if (types[ui] == .any_value) 1 else 0;
                        }
                    }
                }
            },
            .i3 => |inst| {
                const a0 = aliases[ui - 1 - inst.arg0];
                const a1 = aliases[ui - 1 - inst.arg1];
                const a2 = aliases[ui - 1 - inst.arg2];
                inst_out.op = switch (inst.op) {
                    .PROC => .PROC,
                    .SECTION => .SECTION,
                    .LIST_SECTION => .LIST_SECTION,
                    .ARRAY_SLICE => .ARRAY_SLICE,
                    .LIST_SLICE => .LIST_SLICE,
                    .SET_SLOT => .SET_SLOT,
                    .SET_FIELD => .SET_FIELD,
                    .MAKE_SUM => .MAKE_SUM,
                    .MAKE_ANYVALUE => .MAKE_ANYVALUE,
                };
                inst_out.arg0 = .{ .reg = a0, .loc = locs[a0] };
                inst_out.arg1 = .{ .reg = a1, .loc = locs[a1] };
                inst_out.arg2 = .{ .reg = a2, .loc = locs[a2] };

                if (inst.op == .MAKE_SUM) {
                    switch (types[ui]) {
                        .sum => |cases| {
                            const tag_b = if (cases.len <= 1) @as(u32, 0) else @as(u32, std.math.log2_int_ceil(usize, cases.len));
                            inst_out.aux = @intCast(sizes[ui]);
                            inst_out.aux2 = tag_b;
                        },
                        else => {},
                    }
                } else if (inst.op == .SET_SLOT or inst.op == .SECTION or inst.op == .ARRAY_SLICE) {
                    switch (types[a0]) {
                        .array => |a| {
                            inst_out.aux = @intCast(type_checker.bitSizeType(a.elem) catch 0);
                            inst_out.aux_type = a.elem;
                        },
                        else => {},
                    }
                } else if (inst.op == .LIST_SECTION or inst.op == .LIST_SLICE) {
                    switch (types[a0]) {
                        .list => |l| {
                            inst_out.aux = @intCast(type_checker.bitSizeType(l.elem) catch 0);
                            inst_out.aux_type = l.elem;
                        },
                        else => {},
                    }
                } else if (inst.op == .SET_FIELD) {
                    const prod_ty = types[a0];
                    const static_idx = getIndexConst(prog, type_checker, ui - 1 - inst.arg1);
                    switch (prod_ty) {
                        .product => |fields| {
                            const fs = try allocator.alloc(u32, fields.len);
                            for (fields, 0..) |f, k| {
                                fs[k] = @intCast(type_checker.bitSizeType(f) catch 0);
                            }
                            inst_out.field_sizes = fs;
                            if (static_idx) |field_idx| {
                                var bit_offset: usize = 0;
                                for (0..field_idx) |k| {
                                    bit_offset += fs[k];
                                }
                                inst_out.aux = @intCast(bit_offset);
                                if (field_idx < fields.len) {
                                    inst_out.aux2 = fs[field_idx];
                                }
                            }
                        },
                        else => {},
                    }
                }
            },
        }

        try instructions.append(allocator, inst_out);

        for (jmp_indices.items) |idx_to_fix| {
            instructions.items[idx_to_fix].aux = @intCast(instructions.items.len);
        }
    }

    const out_reg = aliases[N - 1];
    const out_loc = locs[out_reg];
    const out_byte_len = (sizes[N - 1] + 7) / 8;
    const out_type = try type_checker.anyType(types[N - 1]);

    return BytecodeProg{
        .instructions = try instructions.toOwnedSlice(allocator),
        .num_locals = @intCast(N),
        .out_reg = out_reg,
        .out_loc = out_loc,
        .out_byte_len = out_byte_len,
        .out_type = out_type,
        .out_from_callee = switch (prog.nodes[N - 1]) {
            .i2 => |inst| inst.op == .APPLY,
            else => false,
        },
        .allocator = allocator,
    };
}
