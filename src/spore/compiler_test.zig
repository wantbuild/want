const std = @import("std");
const spore = @import("root.zig");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");
const myc = @import("mycelium");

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

/// compileSource compiles a single-file package, writing diagnostics into
/// `diags` (owned by the caller, which must keep the `store` alive).
fn compileSource(store: *stores.Mem, diags: *spore.Diagnostics, source: []const u8) !spore.Module {
    var compiler = spore.Compiler.init(std.testing.allocator, spore.preamble, noop_source);
    defer compiler.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents = source }};
    return compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..], diags);
}

fn fresh() struct { store: stores.Mem, diags: spore.Diagnostics, allocator: std.mem.Allocator } {
    const allocator = std.testing.allocator;
    return .{
        .store = stores.Mem.init(allocator),
        .diags = spore.Diagnostics.init(allocator),
        .allocator = allocator,
    };
}

fn compileOk(source: []const u8) !struct { store: stores.Mem, diags: spore.Diagnostics, output: spore.Module } {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    errdefer store.deinit();
    var diags = spore.Diagnostics.init(allocator);
    errdefer diags.deinit();
    const output = try compileSource(&store, &diags, source);
    return .{ .store = store, .diags = diags, .output = output };
}

test "compiler empty package" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(allocator);
    defer diags.deinit();
    const files: [0]spore.File = .{};
    var compiler = spore.Compiler.init(allocator, spore.preamble, noop_source);
    defer compiler.deinit();
    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..], &diags);

    try std.testing.expectEqual(@as(usize, 0), diags.count());
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "compiler records an expected-directive diag for a literal at top level" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "42");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("expected a directive", d.diags.items.items[0].msg);
    // The literal is not a directive, so nothing is exported.
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "compiler import directive" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(import \"foo\" \"bar\")");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "stdlib strings compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const files: [0]spore.File = .{};
    var compiler = spore.Compiler.init(std.testing.allocator, spore.preamble, noop_source);
    defer compiler.deinit();
    const output = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], &d.diags);

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "init is unset without a main directive" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def x 1)\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expect(output.init == null);
}

test "main on a closure-shaped lambda def sets init to a Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(main entry)\n(def entry (#closure \\{} B8 {42}))\n");
    const init = output.init orelse return error.ExpectedInit;
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "main on a literal wraps it in a Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(main \"hello\")\n");
    const init = output.init orelse return error.ExpectedInit;
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "main on an undefined symbol records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(main missing)\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("main refers to an undefined symbol", d.diags.items.items[0].msg);
    try std.testing.expect(output.init == null);
}

test "a single-argument main's in is the argument's type, not a Product" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // mvm.apply hands main its marshalled argument as the whole input, so a
    // one-parameter lambda's entrypoint input is the parameter cell itself.
    const output = try compileSource(&d.store, &d.diags, "(main f)\n(def f \\{x: B32} B32 {x})\n");
    const init = output.init orelse return error.ExpectedInit;
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(.PROC, init._type.type2.code);

    var ht = try myc.dyn.HeapType.init(std.testing.io, std.testing.allocator, d.store.ro(), init._type);
    defer ht.deinit();
    const in_at = ht.x.proc.in;
    var in_ht = try myc.dyn.HeapType.init(std.testing.io, std.testing.allocator, d.store.ro(), in_at);
    defer in_ht.deinit();
    // The in must be B32 (Array[Bit, 32]) directly — not Product[B32].
    try std.testing.expect(in_ht.x == .array);
    try std.testing.expectEqual(@as(u32, 32), in_ht.x.array.len);
}

test "main on a multi-parameter lambda def records a MainArity diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(main add)\n(def add (#closure \\{a: B32, b: B32} B32 {42}))\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("main accepts at most one parameter", d.diags.items.items[0].msg);
    try std.testing.expect(output.init == null);
}

test "duplicate main directive records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(main 1)\n(main 2)\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("duplicate main directive", d.diags.items.items[0].msg);
    try std.testing.expect(output.init != null);
}

test "def with a let body compiles to a Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {(#let {x: 42} x)})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "lambda let with an undefined symbol records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {(#let {x: 42} missing)})\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("undefined symbol", d.diags.items.items[0].msg);
    // The failed body is recorded but the def is still recovered into the
    // module.
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a side-effectful let binds into the lambda body's scope" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {(let x 42) x})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a side-effectful let shadows a parameter" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{a: B8} B8 {(let a 7) a})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a side-effectful let can rebind a name" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {(let x 1) (let x 2) x})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a side-effectful let's value is a unit, so a tail let in a non-unit lambda records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {(let x 42)})\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a side-effectful let as the tail of a Unit lambda compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} Unit {(let x 42)})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a side-effectful let with a non-symbol binding records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {(let 5 6)})\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("unsupported expression form", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a side-effectful let with an undefined symbol in the value records diags" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {(let x missing) x})\n");

    // The value `missing` is undefined, and because the binding never
    // succeeded the later reference to `x` is undefined too.
    try std.testing.expectEqual(@as(usize, 2), d.diags.count());
    try std.testing.expectEqualStrings("undefined symbol", d.diags.items.items[0].msg);
    try std.testing.expectEqualStrings("undefined symbol", d.diags.items.items[1].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "an unknown #prim at the head of an SExpr records a semantic diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {(#bogus 42)})\n");

    // `#bogus` parses fine; the compiler rejects it as a semantic error.
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("no such primitive", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "an unknown #prim directive records a semantic diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(#bogus 1 2)\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("no such primitive", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "multi-error recovery collects independent failing defs" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def good \\{} B8 {42})\n" ++
        "(def bad1 \\{} B8 {missing1})\n" ++
        "(def bad2 \\{} B8 {missing2})\n" ++
        "(def bad3 \\{} B8 {missing3})\n");

    // Three independent failures; each failed body is recorded while the
    // def itself is recovered, so all four defs reach the module.
    try std.testing.expectEqual(@as(usize, 3), d.diags.count());
    for (d.diags.items.items) |dg| {
        try std.testing.expectEqualStrings("undefined symbol", dg.msg);
    }
    try std.testing.expectEqual(@as(usize, 4), output.ns.len);
}

test "lambda body records multiple independent errors" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} Unit {missing1 missing2})\n");

    // Two independent undefined-symbol errors in the same lambda body.
    try std.testing.expectEqual(@as(usize, 2), d.diags.count());
    for (d.diags.items.items) |dg| {
        try std.testing.expectEqualStrings("undefined symbol", dg.msg);
    }
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "def with a lambda value compiles to a Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} Unit {42})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "def with a #proc directive lambda value compiles to a Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f (#proc \\{} Unit {42}))\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "def with a #closure directive lambda value compiles to a Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f (#closure \\{} Unit {42}))\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "#proc directive on a non-lambda records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f (#proc 42))\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("expected a lambda", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "#proc on a lambda that closes over a variable records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // x is f's runtime parameter: a proc has no closure-context parameter,
    // so the reference cannot be closed over at compile time. The failing
    // statement is recorded and skipped; the trailing 42 keeps the body
    // non-empty, so f itself still compiles.
    const output = try compileSource(&d.store, &d.diags, "(def f \\{x: B32} B32 {(#proc \\{} Unit {x}) 42})\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("variable cannot be closed over at compile time", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "#proc on a lambda that closes over a let binding records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {(#let {x: 1} (#proc \\{} Unit {x})) 42})\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("variable cannot be closed over at compile time", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "#closure on a lambda that closes over a variable compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{x: B32} B32 {(#closure \\{y: B8} AnyValue {(concat x y)}) 42})\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a plain lambda that closes over a variable compiles to a closure" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{x: B32} B32 {\\{y: B8} AnyValue {(concat x y)} 42})\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a plain lambda with no captures compiles to a proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Nothing outside the inner lambda is referenced, so the auto rule
    // compiles a plain proc; #proc on the same body must also succeed.
    const output = try compileSource(&d.store, &d.diags, "(def f \\{x: B32} B32 {(#proc \\{} Unit {42}) 42})\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a lambda's own let bindings do not force a closure" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // x is bound by the lambda's own #let, so the body closes over nothing.
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {(#proc \\{} Unit {(#let {x: 1} x)}) 42})\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "main on a lambda-defined def sets init to a Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(main f)\n(def f \\{} Unit {42})\n");
    const init = output.init orelse return error.ExpectedInit;
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "main on a multi-parameter lambda-defined def records a MainArity diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(main add)\n(def add \\{a: B32, b: B32} B32 {(concat a b)})\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("main accepts at most one parameter", d.diags.items.items[0].msg);
    try std.testing.expect(output.init == null);
}

test "lambda return type constrains the body's expected type" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The body emits a 7 at the declared B8 width; 7 fits, so it compiles.
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {7})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "lambda return type rejects an out-of-range body" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B8 {300})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
    // The def is recovered: the failed body is recorded but the definition
    // still exists so the rest of the module compiles.
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "lambda return type rejects an untyped parameter body" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A lambda whose body is a parameter can't be proven to be a B8 bit
    // string, so the expected type cannot be satisfied.
    const output = try compileSource(&d.store, &d.diags, "(def f \\{x: AnyValue} B8 {x})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "add on two B32 parameters compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{a: B32, b: B32} B32 {(add a b)})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "add on unequal widths records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{a: B32, b: B16} B32 {(add a b)})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("add requires two equally-sized Array[Bit, n] arguments", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "add on an untyped parameter records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{a: B32, b: AnyValue} B32 {(add a b)})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("add requires two equally-sized Array[Bit, n] arguments", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "add on an unsupported equal width records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{a: B16, b: B16} B16 {(add a b)})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("add currently supports only Array[Bit, 32]", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "add on short literal operands succeeds (widened to B32)" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Literal operands are widened to B32 by head-driven inference, so
    // (add 1 2) compiles as adding two 32-bit values.
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} B32 {(add 1 2)})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed product literal widens numbers to field widths" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, "(def f \\{} (Product {a: B8, b: B16}) {(#typed (Product {a: B8, b: B16}) {a: 7, b: 300})})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "macro definition is dropped from module output" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A `#macro` definition has no runtime representation, so it must not
    // appear in the module's namespace.
    const output = try compileSource(&d.store, &d.diags, "(def Maybe (#macro {elem} (Sum elem Unit)))\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "def value expands a macro" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // `(def MyBox (Box 1))` expands the Box macro to `(Product 1)`.
    // The macro itself stays out of the namespace; only the alias remains.
    const output = try compileSource(&d.store, &d.diags, "(def Box (#macro {elem} (Product elem)))\n(def MyBox (Box 1))\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "proc call with B32 param infers literal width" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The literal 5 is widened to B32 to match the declared param type.
    // This test verifies the compiler accepts the widened literal.
    _ = try compileSource(&d.store, &d.diags, "(def id \\{x: B32} B32 {x})\n(def f \\{} B32 {(id 5)})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "preamble macro is available globally" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The preamble defines `Maybe` as a macro; it can be called without a local
    // definition. The macro itself stays out of the namespace; only the `Unit`
    // value and the `MyMaybe` alias remain.
    const output = try compileSource(&d.store, &d.diags, "(def Unit (Product))\n(def MyMaybe (Maybe 1))\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 2), output.ns.len);
}

test "macro called with wrong arity records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def Maybe (#macro {elem} (Sum elem Unit)))\n(def Bad (Maybe B8 B16))\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("macro called with the wrong number of arguments", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "macro with non-symbol parameter records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def Bad (#macro {42} 1))\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("macro parameters must be a tuple of symbols", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "macro definition must take exactly two arguments" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def Bad (#macro {a}))\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("macro called with the wrong number of arguments", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "def with a Struct type value compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A Struct type def is a structural type alias, so it compiles and enters
    // the namespace like any other type reference.
    const output = try compileSource(&d.store, &d.diags, "(def Point (Struct {x: B8, y: B16}))\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed struct literal compiles order-independently" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The value names the fields out of declaration order; the compiler must
    // reorder them by the StructDesc name->index map.
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} Unit {(#typed (Struct {x: B8, y: B16}) {y: 300, x: 7})})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed struct literal names an unknown field" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} Unit {(#typed (Struct {x: B8, y: B16}) {z: 7, y: 8})})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed struct literal duplicates a field" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} Unit {(#typed (Struct {x: B8, y: B16}) {x: 7, x: 8})})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("struct literal names a field more than once", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed struct literal omits a field" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} Unit {(#typed (Struct {x: B8, y: B16}) {x: 7})})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("struct literal must name every field exactly once", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "struct type alias resolves in typed" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A named Struct type, referenced through an alias, still resolves to the
    // struct layout so the typed literal is name-checked and reordered.
    const output = try compileSource(&d.store, &d.diags, "(def Point (Struct {x: B8, y: B16}))\n" ++
        "(def P Point)\n" ++
        "(def f \\{} X {(#typed P {y: 300, x: 7})})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 3), output.ns.len);
}

test "def with a TaggedUnion type value compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def Shape (TaggedUnion {circle: B16, square: B32}))\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed tagged union literal names an undeclared case" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} Unit {(#typed (TaggedUnion {a: B8, b: B16}) {z: 7})})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed tagged union literal must name exactly one case" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Two named cases in the value is an error: a union literal selects one.
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} () {(#typed (TaggedUnion {a: B8, b: B16}) {a: 7, b: 8})})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a tagged union literal must name exactly one case", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed tagged union with a non-table value is rejected" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} () {(#typed (TaggedUnion {a: B8}) 7)})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a tagged union value must be a name-keyed table", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed tagged union rejects a case with no static width" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // String has no statically-known width, so its alignment is out of scope.
    const output = try compileSource(&d.store, &d.diags, "(def f \\{} () {(#typed (TaggedUnion {s: String}) {s: \"hi\"})})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("tagged union cases must have statically-known widths", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed tagged union alias resolves in typed" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def Shape (TaggedUnion {c: B8, s: B32}))\n" ++
        "(def S Shape)\n" ++
        "(def f \\{} () {(#typed S {c: 7})})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 3), output.ns.len);
}

test "call syntax on a list rejects assignment" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{l: (List Byte)} AnyValue {(l 0 7)})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("lists support only access; slot assignment is array-only", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "call syntax rejects an unknown struct field" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def S (Struct {a: B8}))\n(def f \\{x: S} AnyValue {(x c)})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("struct literal names an undeclared field", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 2), output.ns.len);
}

test "call syntax rejects an unknown union case" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def U (TaggedUnion {n: B8}))\n(def f \\{x: U} AnyValue {(x c)})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a tagged union literal names an undeclared case", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 2), output.ns.len);
}

test "call syntax requires a B32 index" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A B8-typed index is not a usize: the access does not compile.
    const output = try compileSource(&d.store, &d.diags, "(def f \\{xs: (Array Bit 8), i: B8} AnyValue {(xs i)})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "call syntax rejects a product index out of range" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(def f \\{p: (Product {a: B8, b: B32})} AnyValue {(p 2)})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("FieldOutOfRange", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed product literal infers list and numeric field types" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A Product field with type (List String) must compile `[...}` into a List;
    // a B8 field must accept a small integer. This exercises Bug 1: before
    // the fix, compileProductVals passed null as the expected type, so list
    // literals in product fields could not be inferred.
    _ = try compileSource(&d.store, &d.diags, "(def f \\{} (Product {a: (List String), b: B8}) {(#typed (Product {a: (List String), b: B8}) {a: [\"hi\", \"yo\"], b: 42})})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "typed product literal with empty list field" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Empty list in a product field: for(1..0) overflowed usize with -1 in
    // compileListLiteral before Bug 2 fix.
    _ = try compileSource(&d.store, &d.diags, "(def f \\{} (Product {a: (List String)}) {(#typed (Product {a: (List String)}) {a: []})})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "typed product literal with nested list-of-product and empty list" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, "(def Mount (Product {dst: String, src: B8}))\n" ++
        "(def f \\{} (Product {mounts: (List Mount)}) {(#typed (Product {mounts: (List Mount)}) {mounts: []})})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "list literal accepts proc-call elements" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A (List T) literal whose elements are proc calls (dynamic results) must
    // compile: before the fix, compileListLiteral compiled each element with
    // the strict element type, and compileApply rejected the non-any expected
    // type for a proc call.
    _ = try compileSource(&d.store, &d.diags, "(def Mount (Product {dst: String, src: B8}))\n" ++
        "(def mkMount \\{d : String} Mount { (#typed Mount {dst: d, src: 1}) })\n" ++
        "(def f \\{} (Product {mounts: (List Mount)}) {(#typed (Product {mounts: (List Mount)}) {mounts: [(mkMount \"/a\"), (mkMount \"/b\")]})})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "zero-argument proc call" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A proc with no parameters is applied with no arguments: before the fix,
    // compileApply rejected any call with fewer than one argument.
    _ = try compileSource(&d.store, &d.diags, "(def zero \\{} B8 { 7 })\n" ++
        "(def f \\{} AnyValue { (zero) })\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "a call argument whose static type disagrees with the callee's declared parameter type is rejected" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
// g declares a 3-parameter input Product[B8, B8, B16], but f's call passes
    // three B8 cells: the strict descriptor-driven matching rejects the last
    // argument's static type (B8 vs the declared B16) at compile time.
    _ = try compileSource(&d.store, &d.diags,
        "(def g \\{a: B8, b: B8, c: B16} B8 {a})\n" ++
        "(def f \\{} AnyValue {(g (typed B8 1) (typed B8 2) (typed B8 3))})\n");
    try std.testing.expect(d.diags.count() > 0);
    var found = false;
    for (d.diags.items.items) |dd| {
        if (std.mem.indexOf(u8, dd.msg, "argument type does not match the proc's declared parameter type") != null) {
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "cid literal compiles to an opaque ref" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A bare `@<64 hex>` is a content address with the opaque reference type.
    _ = try compileSource(&d.store, &d.diags, "(def f \\{} AnyValue { @1111111111111111111111111111111111111111111111111111111111111111 })\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "cid literal coerces to a typed ref" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // In a (Ref T) position a CID literal coerces to the typed reference.
    _ = try compileSource(&d.store, &d.diags, "(def f \\{} (Product {r: (Ref String)}) {(#typed (Product {r: (Ref String)}) {r: @0000000000000000000000000000000000000000000000000000000000000000})})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "cid literal as a list element of typed refs" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A list of (Ref String) whose elements are CID literals, exercising the
    // coercion through compileListLiteral's element typing.
    _ = try compileSource(&d.store, &d.diags, "(def f \\{} (Product {rs: (List (Ref String))}) {(#typed (Product {rs: (List (Ref String))}) {rs: [@1111111111111111111111111111111111111111111111111111111111111111, @2222222222222222222222222222222222222222222222222222222222222222]})})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "cid literal coerces to a 256-bit Array[Bit]" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // In a (Array Bit 256) position (a B256 hash field) a CID literal types
    // the constant directly as that bit array.
    _ = try compileSource(&d.store, &d.diags, "(def f \\{} (Product {hash: (Array Bit 256)}) {(#typed (Product {hash: (Array Bit 256)}) {hash: @0000000000000000000000000000000000000000000000000000000000000000})})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "cid literal coerces to a B256 parameter" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A CID literal passed into a B256-typed parameter (the preamble alias for
    // Array[Bit, 256]) coerces to the 256-bit array.
    _ = try compileSource(&d.store, &d.diags, "(def f \\{h: B256} AnyValue {(#typed (Product {h: B256}) {h: h})})\n(def g \\{} AnyValue {(f @1111111111111111111111111111111111111111111111111111111111111111)})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}
