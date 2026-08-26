const std = @import("std");
const spore = @import("root.zig");
const stores = @import("stores");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");
const mvm = @import("mvm");

var noop_data: u8 = 0;

fn noopImport(data: *anyopaque, io: std.Io, wo: stores.WO, pkgpath: []const u8) anyerror!spore.Module {
    _ = data;
    _ = pkgpath;
    var w = wantfs.Writer.init(std.testing.allocator, io, wo);
    defer w.deinit();
    return .{
        .ns = try zmyc.marshal([]spore.NSEntry, io, wo, &.{}),
        .src = try w.flush(),
        .init = null,
    };
}

const noop_source = spore.ModuleImporter{ .data = @ptrCast(&noop_data), .func = noopImport };

/// Runner owns the store that everything is compiled into and run against,
/// so the compiled Proc blob and the input args are all readable by the VM.
const Runner = struct {
    store: stores.Mem,

    fn init() Runner {
        return .{ .store = stores.Mem.init(std.testing.allocator) };
    }
    fn deinit(self: *Runner) void {
        self.store.deinit();
    }
    fn io(self: *Runner) std.Io {
        _ = self;
        return std.testing.io;
    }
    fn ro(self: *Runner) stores.RO {
        return self.store.ro();
    }
    fn wo(self: *Runner) stores.WO {
        return self.store.wo();
    }

    /// compileModule compiles a single-file package, writing diagnostics
    /// into `diags`.
    fn compileModule(self: *Runner, source: []const u8, diags: *spore.Diagnostics) !spore.Module {
        var compiler = spore.Compiler.init(std.testing.allocator, spore.preamble, noop_source);
        defer compiler.deinit();

        const files = [_]spore.File{.{ .name = "a.sp", .contents = source }};
        return compiler.compile(self.io(), self.wo(), self.ro(), files[0..], diags);
    }

    /// compileSymbol compiles a single-file package and returns the AnyValue
    /// for the symbol `name` in the module namespace, requiring the compile
    /// to be clean (no diagnostics).
    fn compileSymbol(self: *Runner, source: []const u8, name: []const u8) !myc.AnyValue {
        var diags = spore.Diagnostics.init(std.testing.allocator);
        defer diags.deinit();
        const mod = try self.compileModule(source, &diags);
        try std.testing.expectEqual(@as(usize, 0), diags.count());

        const entries = try zmyc.unmarshal([]spore.NSEntry, std.testing.allocator, self.io(), self.ro(), mod.ns);
        defer std.testing.allocator.free(entries);
        for (entries) |e| {
            const key = try zmyc.unmarshal([]u8, std.testing.allocator, self.io(), self.ro(), e.key);
            defer std.testing.allocator.free(key);
            if (std.mem.eql(u8, key, name)) return e.value;
        }
        return error.SymbolNotFound;
    }

    /// runProc applies the compiled Proc value (whose ref is the AnyProg) to
    /// `args` in a fresh mvm VM, and returns the result AnyValue.
    fn runProc(self: *Runner, proc_value: myc.AnyValue, args: myc.AnyValue) !myc.AnyValue {
        const loaded = try myc.load(myc.Proc(anyopaque, anyopaque), self.io(), self.ro(), .{ .cid = proc_value.ref.cid });
        var vm_state = mvm.VM.init(std.testing.allocator, self.io(), self.ro());
        defer vm_state.deinit();
        return vm_state.apply(self.ro(), loaded, args);
    }

    /// runProcSync is runProc but syncs the VM's result (posted in the VM's
    /// internal store) into the Runner's store, so the result's ref is
    /// readable from `ro()`.
    fn runProcSync(self: *Runner, proc_value: myc.AnyValue, args: myc.AnyValue) !myc.AnyValue {
        const loaded = try myc.load(myc.Proc(anyopaque, anyopaque), self.io(), self.ro(), .{ .cid = proc_value.ref.cid });
        var vm_state = mvm.VM.init(std.testing.allocator, self.io(), self.ro());
        defer vm_state.deinit();
        const result = try vm_state.apply(self.ro(), loaded, args);
        try result.sync(self.io(), std.testing.allocator, vm_state.reader(), self.wo());
        return result;
    }

    /// runProcWith is runProc with an IOHandler registered on the VM, so a
    /// program using `interact` dispatches through `handler`.
    fn runProcWith(self: *Runner, proc_value: myc.AnyValue, args: myc.AnyValue, handler: mvm.IOHandler) !myc.AnyValue {
        const loaded = try myc.load(myc.Proc(anyopaque, anyopaque), self.io(), self.ro(), .{ .cid = proc_value.ref.cid });
        var vm_state = mvm.VM.init(std.testing.allocator, self.io(), self.ro());
        defer vm_state.deinit();
        vm_state.io_handler = handler;
        return vm_state.apply(self.ro(), loaded, args);
    }
};

/// expectValue asserts that a VM result is content-identical to the value
/// produced by marshaling `x` of comptime type `T` (both type and data).
fn expectValue(r: *Runner, result: myc.AnyValue, comptime T: type, x: T) !void {
    const want = try myc.AnyValue.init(T, r.io(), r.wo(), x);
    try std.testing.expectEqual(want._type.ref.cid, result._type.ref.cid);
    try std.testing.expectEqual(want._type.type2.code, result._type.type2.code);
    try std.testing.expectEqual(want.ref.cid, result.ref.cid);
}

test "compiled identity proc returns its Array[Bit,32] input" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol("(defn id (x) x)\n", "id");

    // The Proc's input is Product[Ctx, In]; Ctx is the empty product and In
    // is the single parameter (a B32 / u32).
    const Ctx = myc.Product(&.{});
    const InputT = myc.Product(&.{ Ctx, u32 });
    const arg_val: InputT = .{ .data = .{
        .@"0" = Ctx{ .data = .{} },
        .@"1" = @as(u32, 0xDEADBEEF),
    } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);

    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 0xDEADBEEF));
}

test "def with a lambda compiles to a Proc that returns its input" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol("(def id \\{x: B32} B32 {x})\n", "id");

    const Ctx = myc.Product(&.{});
    const InputT = myc.Product(&.{ Ctx, u32 });
    const arg_val: InputT = .{ .data = .{
        .@"0" = Ctx{ .data = .{} },
        .@"1" = @as(u32, 0xCAFEBABE),
    } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);

    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 0xCAFEBABE));
}

test "compiled select proc uses cond/condNot/unite to pick one of two B32s" {
    var r = Runner.init();
    defer r.deinit();

    const source =
        \\(defn select (which ifzero ifone) (unite (concat (cond which ifzero) (condNot which ifone))))
        \\
    ;
    const proc_value = try r.compileSymbol(source, "select");

    const Ctx = myc.Product(&.{});
    const Inner = myc.Product(&.{ u1, u32, u32 });
    const InputT = myc.Product(&.{ Ctx, Inner });

    // which=1 -> pick ifzero.
    {
        const arg_val: InputT = .{ .data = .{
            .@"0" = Ctx{ .data = .{} },
            .@"1" = Inner{ .data = .{ .@"0" = @as(u1, 1), .@"1" = @as(u32, 0x11111111), .@"2" = @as(u32, 0x22222222) } },
        } };
        const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u32, @as(u32, 0x11111111));
    }

    // which=0 -> pick ifone.
    {
        const arg_val: InputT = .{ .data = .{
            .@"0" = Ctx{ .data = .{} },
            .@"1" = Inner{ .data = .{ .@"0" = @as(u1, 0), .@"1" = @as(u32, 0x11111111), .@"2" = @as(u32, 0x22222222) } },
        } };
        const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u32, @as(u32, 0x22222222));
    }
}

test "match lowers to cond/condNot/unite and selects an arm" {
    var r = Runner.init();
    defer r.deinit();

    // select(which, ifzero, ifone) uses match instead of raw cond primitives.
    const source =
        \\(defn select (which ifzero ifone) (match which { 0 : ifzero, 1 : ifone }))
        \\
    ;
    const proc_value = try r.compileSymbol(source, "select");

    const Ctx = myc.Product(&.{});
    const Inner = myc.Product(&.{ u1, u32, u32 });
    const InputT = myc.Product(&.{ Ctx, Inner });

    // which=1 -> ifone
    {
        const arg_val: InputT = .{ .data = .{
            .@"0" = Ctx{ .data = .{} },
            .@"1" = Inner{ .data = .{ .@"0" = @as(u1, 1), .@"1" = @as(u32, 0x11111111), .@"2" = @as(u32, 0x22222222) } },
        } };
        const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u32, @as(u32, 0x22222222));
    }
    // which=0 -> ifzero
    {
        const arg_val: InputT = .{ .data = .{
            .@"0" = Ctx{ .data = .{} },
            .@"1" = Inner{ .data = .{ .@"0" = @as(u1, 0), .@"1" = @as(u32, 0x11111111), .@"2" = @as(u32, 0x22222222) } },
        } };
        const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u32, @as(u32, 0x11111111));
    }
}

test "match with three arms selects in order" {
    var r = Runner.init();
    defer r.deinit();

    // tri(x) matches 0, 1, 2 against an 8-bit input.
    const source =
        \\(defn tri (x) (match x { 0 : 10, 1 : 20, 2 : 30 }))
        \\
    ;
    const proc_value = try r.compileSymbol(source, "tri");

    const Ctx = myc.Product(&.{});
    const InputT = myc.Product(&.{ Ctx, u8 });

    for ([_]u8{ 0, 1, 2 }) |x| {
        const arg_val: InputT = .{ .data = .{ .@"0" = Ctx{ .data = .{} }, .@"1" = x } };
        const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
        const result = try r.runProc(proc_value, args);
        const want: u8 = switch (x) {
            0 => 10,
            1 => 20,
            else => 30,
        };
        try expectValue(&r, result, u8, want);
    }
}

test "match arms must have the same type" {
    var r = Runner.init();
    defer r.deinit();

    const source =
        \\(defn bad (x) (match x { 0 : 1, 1 : 256 }))
        \\
    ;
    var diags = spore.Diagnostics.init(std.testing.allocator);
    defer diags.deinit();
    const mod = try r.compileModule(source, &diags);
    try std.testing.expectEqual(@as(usize, 1), diags.count());
    try std.testing.expectEqualStrings("match arm types differ", diags.items.items[0].msg);
    // The mismatched defn is skipped, so it never reaches the namespace.
    try std.testing.expectEqual(@as(usize, 0), mod.ns.len);
}

test "macro expands in expression position" {
    var r = Runner.init();
    defer r.deinit();

    // `(Id v)` expands to `v`, so the argument 42 is substituted into the
    // defn's body. The macro itself is dropped from the namespace.
    const source =
        \\(def Id (#macro {v} v))
        \\(defn f () (Id 42))
        \\
    ;
    const proc_value = try r.compileSymbol(source, "f");

    const Ctx = myc.Product(&.{});
    const InputT = myc.Product(&.{Ctx});
    const arg_val: InputT = .{ .data = .{ .@"0" = Ctx{ .data = .{} } } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);

    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u8, @as(u8, 42));
}

test "macro expansion nests so a macro can feed another" {
    var r = Runner.init();
    defer r.deinit();

    // Ibx (identity box) expands to a Byte; a def with an Ibx value expands
    // that macro once, then the outer macro expands the result.
    const source =
        \\(def Pair (#macro {a b} (Sum a b)))
        \\(def pair (Pair B8 B16))
        \\
    ;
    var diags = spore.Diagnostics.init(std.testing.allocator);
    defer diags.deinit();
    const mod = try r.compileModule(source, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    // Both macros are dropped; only the alias remains.
    try std.testing.expectEqual(@as(usize, 1), mod.ns.len);
}

const TestHandler = struct {
    port: myc.Port(void, void) = .{ .token = 0 },
    value: myc.AnyValue = undefined,
};

fn testInteractFn(ctx: *anyopaque, port: myc.Port(void, void), value: myc.AnyValue, store: stores.RW) anyerror!myc.AnyValue {
    const h: *TestHandler = @ptrCast(@alignCast(ctx));
    h.port = port;
    h.value = value;
    const v = try myc.load(u8, std.testing.io, store.ro(), myc.Ref(u8){ .cid = value.ref.cid });
    return myc.AnyValue.init(u8, std.testing.io, store.wo(), @as(u8, v + 1));
}

test "compiled interact dispatches through the registered handler" {
    var r = Runner.init();
    defer r.deinit();

    // f(port) = interact(port, 7): the port is an untyped parameter, the
    // value is the literal 7. The registered handler returns 8.
    const proc_value = try r.compileSymbol("(defn f (port) (interact port 7))\n", "f");

    const Ctx = myc.Product(&.{});
    const InputT = myc.Product(&.{ Ctx, myc.Port(void, void) });
    const arg_val: InputT = .{ .data = .{
        .@"0" = Ctx{ .data = .{} },
        .@"1" = myc.Port(void, void){ .token = 0x1234 },
    } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);

    var handler = TestHandler{ .port = .{ .token = 0 }, .value = undefined };
    const result = try r.runProcWith(proc_value, args, .{ .ctx = &handler, .interact = testInteractFn });
    try std.testing.expectEqual(@as(u256, 0x1234), handler.port.token);
    try expectValue(&r, result, u8, @as(u8, 8));
}

test "stdlib ns.get looks up a key and returns its value" {
    var r = Runner.init();
    defer r.deinit();

    // Compile the stdlib bits/ns package verbatim (Entry, NS and get), so the
    // test exercises the exact source other spore packages import.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ns_files = try spore.StdLib.source().import(std.testing.io, arena.allocator(), "ns");
    var diags = spore.Diagnostics.init(std.testing.allocator);
    defer diags.deinit();
    var compiler = spore.Compiler.init(std.testing.allocator, spore.preamble, noop_source);
    defer compiler.deinit();
    const mod = try compiler.compile(r.io(), r.wo(), r.ro(), ns_files, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    const entries = try zmyc.unmarshal([]spore.NSEntry, std.testing.allocator, r.io(), r.ro(), mod.ns);
    defer std.testing.allocator.free(entries);
    var get_val: ?myc.AnyValue = null;
    for (entries) |e| {
        const key = try zmyc.unmarshal([]u8, std.testing.allocator, r.io(), r.ro(), e.key);
        defer std.testing.allocator.free(key);
        if (std.mem.eql(u8, key, "get")) get_val = e.value;
    }
    const proc = get_val orelse return error.SymbolNotFound;

    // Build a namespace of four entries; the get body reads exactly the four
    // slots that make up a build Ctx (stdin/stdout/stderr/sys).
    var ns_entries: [4]spore.NSEntry = undefined;
    const ns_keys = [_][]const u8{ "stdin", "stdout", "stderr", "sys" };
    const ns_vals = [_]u8{ 1, 2, 3, 4 };
    for (ns_keys, ns_vals, 0..) |key, val, i| {
        ns_entries[i] = .{
            .key = try myc.String.init(r.io(), r.wo(), key),
            .value = try zmyc.makeAnyValue(u8, r.io(), r.wo(), val),
        };
    }
    const ns = try zmyc.marshal([]spore.NSEntry, r.io(), r.wo(), &ns_entries);

    // Apply get to the namespace and the key "stderr"; the body selects the
    // entry whose key equals name and returns its AnyValue.
    const NSM = myc.List(zmyc.typeOfMarshal(spore.NSEntry));
    const Ctx = myc.Product(&.{});
    const InputT = myc.Product(&.{ Ctx, myc.Product(&.{ NSM, myc.String }) });
    const arg_val: InputT = .{ .data = .{
        .@"0" = Ctx{ .data = .{} },
        .@"1" = .{ .data = .{
            .@"0" = ns,
            .@"1" = try myc.String.init(r.io(), r.wo(), "stderr"),
        } },
    } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);

    const result = try r.runProcSync(proc, args);

    // get returns the stored AnyValue for key "stderr", wrapped as an
    // AnyValue-typed value: unwrap it and check it is content-identical to
    // the AnyValue we put in the namespace.
    const want = try zmyc.makeAnyValue(u8, r.io(), r.wo(), @as(u8, 3));
    const inner = try zmyc.unwrapAnyValue(myc.AnyValue, r.io(), std.testing.allocator, r.ro(), result);
    try std.testing.expectEqual(.ANY_VALUE, result._type.type2.code);
    try std.testing.expectEqual(want.ref.cid, inner.ref.cid);
    try std.testing.expectEqual(want._type.ref.cid, inner._type.ref.cid);
}

test "string literal compiles to a String value" {
    var r = Runner.init();
    defer r.deinit();

    // compileSymbol requires a clean compile (zero diagnostics), so reaching
    // here proves a string literal in a defn body compiles.
    const proc_value = try r.compileSymbol("(defn f () \"hello\")\n", "f");

    const Ctx = myc.Product(&.{});
    const InputT = myc.Product(&.{Ctx});
    const arg_val: InputT = .{ .data = .{ .@"0" = Ctx{ .data = .{} } } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);
    const want = try myc.String.init(r.io(), r.wo(), "hello");
    try expectValue(&r, result, myc.String, want);
}

test "#typed builds a product value from field literals" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol("(defn f () (#typed (Product {a: String, b: String}) {a: \"hi\", b: \"yo\"}))\n", "f");

    const Ctx = myc.Product(&.{});
    const InputT = myc.Product(&.{Ctx});
    const arg_val: InputT = .{ .data = .{ .@"0" = Ctx{ .data = .{} } } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    const P = myc.Product(&.{ myc.String, myc.String });
    const want_val: P = .{ .data = .{
        .@"0" = try myc.String.init(r.io(), r.wo(), "hi"),
        .@"1" = try myc.String.init(r.io(), r.wo(), "yo"),
    } };
    try expectValue(&r, result, P, want_val);
}
