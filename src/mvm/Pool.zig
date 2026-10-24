const std = @import("std");
const myc = @import("mycelium");
const stores = @import("stores");
const Translator = @import("Translator.zig");

const Self = @This();

/// Type is used to represent types
pub const Type = myc.DynType;
const Ref = u256;
/// Lists are represented as ArrayLists of packed element bytes, regardless of
/// the element type. The entry also carries the element width, so the element
/// count is items.len / (elem_bits / 8). A List value is canonically a
/// Ref[Run[T]] + length; that cell is materialized when the list is flushed.
pub const List = struct {
    items: std.ArrayList(u8) = .empty,
    elem_bits: u32 = 0,

    pub fn deinit(self: *List, a: std.mem.Allocator) void {
        self.items.deinit(a);
    }

    /// count returns the element count. Items are packed bit-exactly
    /// (byte-ceiled), so count*elem_bits <= items.len*8 and the padding is at
    /// most 7 bits: the count is exact for element widths >= 8 bits. Sub-byte
    /// elements (Bit, B1, B4, ...) have an ambiguous tail and are rejected by
    /// the list ops.
    pub fn count(self: List) u32 {
        if (self.elem_bits < 8) return 0;
        return @intCast((@as(u64, self.items.items.len) * 8) / self.elem_bits);
    }
};

const AnyProg = myc.AnyProg;
const AnyValue = myc.AnyValue;
const AnyType = myc.AnyType;
const AnyLazy = myc.AnyLazy;
const CompiledProc = Translator.Compiled;

/// Code
pub const Code = enum(u8) {
    /// no-pool, value should be stored on the stack
    NO_POOL = 0,
    /// value is stored in the misc pool with other []const u8
    MISC = 1,

    // below here are bespoke pools
    TYPE = 2,
    LIST = 3,
    REF = 4,
    ANYPROG = 5,
    ANYVALUE = 6,
    ANYTYPE = 7,
    COMPILED_PROC = 8,
    ANYLAZY = 9,
};

pub fn Index(comptime code_: Code) type {
    return packed struct(u32) {
        const code = code_;
        data: u32,
    };
}

allocator: std.mem.Allocator,

types_: TPool(Type),
/// refs is for storing ref data.
refs: TPool(Ref),
lists: TPool(List),
anyprogs: TPool(AnyProg),
anyvalues: TPool(AnyValue),
anytypes: TPool(AnyType),
anylazys: TPool(AnyLazy),
compiledprocs: TPool(CompiledProc),
/// misc is general purporse storage for values.
misc: TPool([]const u8),

pub fn init(a: std.mem.Allocator) Self {
    return .{
        .allocator = a,
        .types_ = .{},
        .refs = .{},
        .lists = .{},
        .anyprogs = .{},
        .anyvalues = .{},
        .anytypes = .{},
        .anylazys = .{},
        .compiledprocs = .{},
        .misc = .{},
    };
}

/// clear disposes every pooled value and empties the pool, retaining the
/// backing allocations.
pub fn clear(self: *Self, a: std.mem.Allocator) void {
    self.types_.clear(a);
    self.refs.clear(a);
    self.lists.clear(a);
    self.anyprogs.clear(a);
    self.anyvalues.clear(a);
    self.anytypes.clear(a);
    self.anylazys.clear(a);
    self.compiledprocs.clear(a);
    self.misc.clear(a);
}

/// deinit disposes every pooled value and releases the pool's memory.
pub fn deinit(self: *Self, a: std.mem.Allocator) void {
    self.types_.deinit(a);
    self.refs.deinit(a);
    self.lists.deinit(a);
    self.anyprogs.deinit(a);
    self.anyvalues.deinit(a);
    self.anytypes.deinit(a);
    self.anylazys.deinit(a);
    self.compiledprocs.deinit(a);
    self.misc.deinit(a);
}

/// incrRC adjusts the reference count of the pooled value at idx by delta.
/// The index's Code selects the pool and its data is the u32 slot index, so
/// one method serves every kind; decrementing to zero disposes the value and
/// frees its slot immediately. NO_POOL indices are inline stack values and
/// have no reference to count.
pub fn incrRC(self: *Self, idx: anytype, delta: i32) void {
    switch (comptime @TypeOf(idx).code) {
        .NO_POOL => {},
        .MISC => self.misc.incrRC(self.allocator, idx.data, delta),
        .TYPE => self.types_.incrRC(self.allocator, idx.data, delta),
        .LIST => self.lists.incrRC(self.allocator, idx.data, delta),
        .REF => self.refs.incrRC(self.allocator, idx.data, delta),
        .ANYPROG => self.anyprogs.incrRC(self.allocator, idx.data, delta),
        .ANYVALUE => self.anyvalues.incrRC(self.allocator, idx.data, delta),
        .ANYTYPE => self.anytypes.incrRC(self.allocator, idx.data, delta),
        .ANYLAZY => self.anylazys.incrRC(self.allocator, idx.data, delta),
        .COMPILED_PROC => self.compiledprocs.incrRC(self.allocator, idx.data, delta),
    }
}

/// incrCode is incrRC for a runtime code: it adjusts the reference count of the
/// value at `raw` in the pool `code` names.
pub fn incrCode(self: *Self, code: Code, raw: u32, delta: i32) void {
    switch (code) {
        inline else => |c| self.incrRC(Index(c){ .data = raw }, delta),
    }
}

pub fn addType(self: *Self, x: Type) Index(.TYPE) {
    _ = self;
    _ = x;
    @panic("TODO: Pool.addType is not implemented yet");
}

pub fn dropType(self: *Self, idx: Index(.TYPE)) void {
    self.incrRC(idx, -1);
}

/// addList adds a list to the Pool
/// data should represent the target of the Ref inside the list.
pub fn addList(self: *Self, data: []const u8) Index(.LIST) {
    _ = self;
    _ = data;
    @panic("TODO: Pool.addList is not implemented yet");
}

pub fn dropList(self: *Self, idx: Index(.LIST)) void {
    self.incrRC(idx, -1);
}

/// getRef
pub fn getRef(self: *Self, idx: Index(.REF)) u256 {
    _ = self;
    _ = idx;
    @panic("TODO: Pool.getRef is not implemented yet");
}

/// flushList posts a list's packed element bytes under `key` and returns the
/// canonical {ref, len} cell. `key` is the Run[T] storeKey (0 when the
/// elements carry no refs), which the caller derives from the element type.
pub fn flushList(self: *Self, io: std.Io, wo: stores.WO, key: stores.CID, listIdx: Index(.LIST)) !myc.List(myc.Opaque) {
    const list = self.lists.get(listIdx.data);
    const cid = try wo.post(io, key, list.items.items);
    return .{ .ref = .{ .cid = cid }, .len = list.count() };
}

/// getCompiledProc returns the compiled proc behind a COMPILED_PROC handle.
/// The value is copied out of the pool so the caller can invoke the STF even
/// if that call grows or recycles the pool.
pub fn getCompiledProc(self: *Self, idx: Index(.COMPILED_PROC)) CompiledProc {
    return self.compiledprocs.get(idx.data);
}

/// addT stores x in the pool selected by T's value kind and returns the slot
/// index as a raw word. Only values wider than a stack word are pooled;
/// narrower values are pushed inline instead.
pub fn addT(self: *Self, comptime T: type, x: T) !u32 {
    switch (comptime codeOfT(T)) {
        .TYPE => return self.types_.create(self.allocator, x),
        // Lists grow through the list ops; their slot holds element bytes, not
        // the Ref(Run[T]) + len value.
        .LIST => return error.NotImplemented,
        .REF => return self.refs.create(self.allocator, x.cid),
        .ANYPROG => return self.anyprogs.create(self.allocator, anyProgOf(T, x)),
        .ANYVALUE => return self.anyvalues.create(self.allocator, x),
        .ANYTYPE => return self.anytypes.create(self.allocator, x),
        .ANYLAZY => return self.anylazys.create(self.allocator, x),
        .COMPILED_PROC => return self.compiledprocs.create(self.allocator, x),
        .MISC => {
            var y = x;
            const bytes = try self.allocator.dupe(u8, myc.asBytes(T, &y));
            errdefer self.allocator.free(bytes);
            return try self.misc.create(self.allocator, bytes);
        },
        .NO_POOL => unreachable,
    }
}

/// getT reconstructs the value stored at slot `raw` from the pool selected by
/// T's value kind.
pub fn getT(self: *Self, comptime T: type, raw: u32) !T {
    switch (comptime codeOfT(T)) {
        .TYPE => return self.types_.get(raw),
        .LIST => return error.NotImplemented,
        .REF => return .{ .cid = self.refs.get(raw) },
        .ANYPROG => return anyProgTo(T, self.anyprogs.get(raw)),
        .ANYVALUE => return self.anyvalues.get(raw),
        .ANYTYPE => return self.anytypes.get(raw),
        .ANYLAZY => return self.anylazys.get(raw),
        .COMPILED_PROC => return self.compiledprocs.get(raw),
        .MISC => {
            const bytes = self.misc.get(raw);
            var y: T = undefined;
            const dst = myc.asBytes(T, &y);
            // A MISC entry is exactly the tight byte image of a value, so the
            // source usually covers the destination; only zero the tail when
            // it does not.
            if (bytes.len >= dst.len) {
                @memcpy(dst, bytes[0..dst.len]);
            } else {
                @memset(dst, 0);
                @memcpy(dst[0..bytes.len], bytes);
            }
            return y;
        },
        .NO_POOL => unreachable,
    }
}

/// codeOfT maps a comptime mycelium value type to the pool its value belongs
/// to. Values that are not one of the known kinds live as raw packed bytes in
/// misc.
fn codeOfT(comptime T: type) Code {
    if (T == Type) return .TYPE;
    if (T == CompiledProc) return .COMPILED_PROC;
    if (T == AnyValue) return .ANYVALUE;
    if (T == AnyType) return .ANYTYPE;
    if (T == AnyProg) return .ANYPROG;
    if (T == AnyLazy) return .ANYLAZY;
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => blk: {
            if (@hasDecl(T, "is_ref")) break :blk .REF;
            // Proc and Lazy wrap an AnyProg; their other fields are static.
            if (@hasField(T, "prog")) break :blk .ANYPROG;
            if (@hasDecl(T, "elem") and @hasField(T, "ref")) break :blk .LIST;
            break :blk .MISC;
        },
        else => .MISC,
    };
}

fn anyProgOf(comptime T: type, x: T) AnyProg {
    if (T == AnyProg) return x;
    return x.prog;
}

fn anyProgTo(comptime T: type, p: AnyProg) T {
    if (T == AnyProg) return p;
    return .{ .prog = p };
}

/// TPool is a typed pool of objects.
///
/// Slots are addressed by plain u32 indices; the wrapping Pool maps them to
/// typed Index(code) handles. Slots carry a reference count. A slot whose
/// ref_count reaches zero is disposed and freed immediately: the tail slot is
/// popped, any other slot goes on the recycled freelist. Dead slots
/// (ref_count == 0) are skipped when the pool is cleared or deinitialized.
fn TPool(comptime T: type) type {
    return struct {
        pub const Entry = struct {
            /// ref_count == 0 marks the slot as dead. Live values start at 1.
            ref_count: u32 = 0,
            value: T,
        };
        values: std.ArrayList(Entry) = .empty,
        /// recycled is a freelist of ids that can be reused
        recycled: std.ArrayList(u32) = .empty,

        /// reserveIndex returns an unused slot. Its value is undefined until
        /// the caller writes it (create does), so dead slots are skipped by
        /// disposal. Freelist ids are validated on pop: shrinking the pool at
        /// the tail can strand ids that are now out of range.
        pub fn reserveIndex(self: *@This(), a: std.mem.Allocator) !u32 {
            while (self.recycled.pop()) |idx| {
                if (idx < self.values.items.len and self.values.items[idx].ref_count == 0) {
                    return idx;
                }
            }
            const idx: u32 = @intCast(self.values.items.len);
            try self.values.append(a, .{ .value = undefined });
            return idx;
        }

        /// create stores x in a fresh slot with a single reference.
        pub fn create(self: *@This(), a: std.mem.Allocator, x: T) !u32 {
            const idx = try self.reserveIndex(a);
            self.values.items[idx] = .{ .ref_count = 1, .value = x };
            return idx;
        }

        /// incrRC adjusts the slot's reference count by delta. A decrement to
        /// zero disposes the value and frees the slot immediately.
        pub fn incrRC(self: *@This(), a: std.mem.Allocator, idx: u32, delta: i32) void {
            const entry = &self.values.items[idx];
            if (delta >= 0) {
                entry.ref_count += @intCast(delta);
                return;
            }
            const dec: u32 = @intCast(-delta);
            std.debug.assert(entry.ref_count >= dec);
            entry.ref_count -= dec;
            if (entry.ref_count == 0) {
                // The slot is dead now, so dispose and free it directly: the
                // liveness check in releaseIndex would skip the dispose.
                dispose(a, &entry.value);
                entry.value = undefined;
                self.recycle(a, idx);
            }
        }

        /// releaseIndex frees the slot unconditionally. Prefer incrRC(idx, -1)
        /// when dropping a reference; reach for this only when the caller
        /// knows no other references remain.
        pub fn releaseIndex(self: *@This(), a: std.mem.Allocator, idx: u32) void {
            std.debug.assert(idx < self.values.items.len);
            const entry = &self.values.items[idx];
            if (entry.ref_count != 0) {
                dispose(a, &entry.value);
                entry.value = undefined;
            }
            entry.ref_count = 0;
            self.recycle(a, idx);
        }

        /// recycle pops a trailing dead slot, or parks the id on the freelist
        /// for reuse. Stale freelist ids are dropped by reserveIndex, not here.
        fn recycle(self: *@This(), a: std.mem.Allocator, idx: u32) void {
            if (idx + 1 == self.values.items.len) {
                self.values.items.len -= 1;
                return;
            }
            self.recycled.append(a, idx) catch {
                // Out of memory: the dead slot is simply never reused.
            };
        }

        pub fn get(self: *@This(), idx: u32) T {
            return self.values.items[idx].value;
        }

        pub fn getPtr(self: *@This(), idx: u32) *T {
            return &self.values.items[idx].value;
        }

        pub fn set(self: *@This(), idx: u32, x: T) void {
            self.values.items[idx].value = x;
        }

        /// len returns the number of slots, live and dead.
        pub fn len(self: *@This()) usize {
            return self.values.items.len;
        }

        /// clear disposes every live value and empties the pool, retaining
        /// the underlying allocations for reuse.
        pub fn clear(self: *@This(), a: std.mem.Allocator) void {
            for (self.values.items) |*entry| {
                if (entry.ref_count != 0) dispose(a, &entry.value);
                entry.ref_count = 0;
            }
            self.values.clearRetainingCapacity();
            self.recycled.clearRetainingCapacity();
        }

        /// deinit disposes every live value and releases the pool's memory.
        pub fn deinit(self: *@This(), a: std.mem.Allocator) void {
            self.clear(a);
            self.values.deinit(a);
            self.recycled.deinit(a);
        }

        /// dispose releases the resources a value owns. Types that declare a
        /// deinit(Allocator) hook are disposed through it; other values are
        /// plain data owned entirely by the pool.
        fn dispose(a: std.mem.Allocator, value: *T) void {
            if (comptime hasDeinit()) {
                value.deinit(a);
                return;
            }
            // The misc pool holds owned []const u8; free the buffer.
            if (comptime isSlice()) a.free(value.*);
        }

        inline fn hasDeinit() bool {
            return switch (@typeInfo(T)) {
                .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(T, "deinit"),
                else => false,
            };
        }

        inline fn isSlice() bool {
            return switch (@typeInfo(T)) {
                .pointer => |p| p.size == .slice and p.child == u8,
                else => false,
            };
        }
    };
}

const testing = std.testing;

test "TPool create, incrRC, and immediate free at zero" {
    const a = testing.allocator;
    var pool: TPool(u32) = .{};
    defer pool.deinit(a);

    const idx = try pool.create(a, 7);
    try testing.expectEqual(@as(u32, 0), idx);
    try testing.expectEqual(@as(u32, 1), pool.values.items[idx].ref_count);
    try testing.expectEqual(@as(u32, 7), pool.get(idx));

    pool.incrRC(a, idx, 2);
    try testing.expectEqual(@as(u32, 3), pool.values.items[idx].ref_count);
    pool.incrRC(a, idx, -1);
    try testing.expectEqual(@as(u32, 2), pool.values.items[idx].ref_count);
    try testing.expectEqual(@as(usize, 1), pool.len());

    pool.incrRC(a, idx, -2);
    try testing.expectEqual(@as(usize, 0), pool.len());

    // The freed tail slot is handed out again, without growing the pool.
    const idx2 = try pool.create(a, 8);
    try testing.expectEqual(idx, idx2);
    try testing.expectEqual(@as(u32, 8), pool.get(idx2));
}

test "TPool recycles freed interior slots" {
    const a = testing.allocator;
    var pool: TPool(u32) = .{};
    defer pool.deinit(a);

    const first = try pool.create(a, 1);
    _ = try pool.create(a, 2);
    _ = try pool.create(a, 3);

    pool.incrRC(a, first, -1);
    try testing.expectEqual(@as(usize, 3), pool.len());

    const reused = try pool.create(a, 4);
    try testing.expectEqual(first, reused);
    try testing.expectEqual(@as(u32, 4), pool.get(reused));
}

test "TPool ignores out-of-range freelist ids" {
    const a = testing.allocator;
    var pool: TPool(u32) = .{};
    defer pool.deinit(a);

    _ = try pool.create(a, 1);
    try pool.recycled.append(a, 42); // stale id from an earlier tail shrink

    const idx = try pool.reserveIndex(a);
    try testing.expectEqual(@as(u32, 1), idx);
    try testing.expectEqual(@as(usize, 2), pool.len());
}

test "TPool disposes values through a deinit hook" {
    const a = testing.allocator;
    var pool: TPool(std.ArrayList(u8)) = .{};
    defer pool.deinit(a);

    var freed: std.ArrayList(u8) = .empty;
    try freed.append(a, 'x');
    const freed_idx = try pool.create(a, freed);

    var kept: std.ArrayList(u8) = .empty;
    try kept.append(a, 'y');
    _ = try pool.create(a, kept);

    // Dropping the last reference frees the list's buffer; deinit frees the
    // value that is still live.
    pool.incrRC(a, freed_idx, -1);
}

test "TPool clear disposes live values and stays reusable" {
    const a = testing.allocator;
    var pool: TPool(std.ArrayList(u8)) = .{};
    defer pool.deinit(a);

    var l: std.ArrayList(u8) = .empty;
    try l.append(a, 'z');
    _ = try pool.create(a, l);

    pool.clear(a);
    try testing.expectEqual(@as(usize, 0), pool.len());

    var l2: std.ArrayList(u8) = .empty;
    try l2.append(a, 'w');
    const idx = try pool.create(a, l2);
    try testing.expectEqual(@as(u32, 1), pool.values.items[idx].ref_count);
}

test "Pool.incrRC dispatches for every code" {
    const a = testing.allocator;
    var pool = Self.init(a);
    defer {
        pool.types_.deinit(a);
        pool.refs.deinit(a);
        pool.lists.deinit(a);
        pool.anyprogs.deinit(a);
        pool.anyvalues.deinit(a);
        pool.anytypes.deinit(a);
        pool.compiledprocs.deinit(a);
        pool.misc.deinit(a);
    }

    const type_idx = Index(.TYPE){ .data = try pool.types_.create(a, .{ .bit = .{} }) };
    pool.incrRC(type_idx, -1);
    try testing.expectEqual(@as(usize, 0), pool.types_.len());

    var l: List = .{ .elem_bits = 8 };
    try l.items.append(a, 'q');
    const list_idx = Index(.LIST){ .data = try pool.lists.create(a, l) };
    pool.dropList(list_idx);
    try testing.expectEqual(@as(usize, 0), pool.lists.len());

    const ref_idx = Index(.REF){ .data = try pool.refs.create(a, 0xdead) };
    pool.incrRC(ref_idx, 1);
    pool.incrRC(ref_idx, -2);
    try testing.expectEqual(@as(usize, 0), pool.refs.len());

    const prog: AnyProg = .{ .ref = .{ .cid = 0 }, .len = 0, .has_data = false };
    const prog_idx = Index(.ANYPROG){ .data = try pool.anyprogs.create(a, prog) };
    pool.incrRC(prog_idx, -1);
    try testing.expectEqual(@as(usize, 0), pool.anyprogs.len());

    const any_type: AnyType = .{ .ref = .{ .cid = 0 }, .type2 = myc.Type2.Bit };
    const type_at_idx = Index(.ANYTYPE){ .data = try pool.anytypes.create(a, any_type) };
    pool.incrRC(type_at_idx, -1);
    try testing.expectEqual(@as(usize, 0), pool.anytypes.len());

    const any_value: AnyValue = .{ .ref = .{ .cid = 0 }, ._type = any_type };
    const value_idx = Index(.ANYVALUE){ .data = try pool.anyvalues.create(a, any_value) };
    pool.incrRC(value_idx, -1);
    try testing.expectEqual(@as(usize, 0), pool.anyvalues.len());

    const hello = try a.dupe(u8, "hello");
    const misc_idx = Index(.MISC){ .data = try pool.misc.create(a, hello) };
    pool.incrRC(misc_idx, -1);
    try testing.expectEqual(@as(usize, 0), pool.misc.len());

    const compiled: CompiledProc = .{ .stf = undefined, .userdata = undefined, .cost = .{} };
    const compiled_idx = Index(.COMPILED_PROC){ .data = try pool.compiledprocs.create(a, compiled) };
    pool.incrRC(compiled_idx, -1);
    try testing.expectEqual(@as(usize, 0), pool.compiledprocs.len());

    // Inline stack values have nothing to count.
    pool.incrRC(Index(.NO_POOL){ .data = 0 }, -1);
}
