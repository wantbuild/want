const std = @import("std");
const spore = @import("../root.zig");
const compiler_mod = @import("compiler.zig");
const stores = @import("stores");
const zmyc = @import("zigcelium");
const wantfs = @import("wantfs");
const myc = @import("mycelium");
const myccanon = @import("myccanon");
const mvm = @import("mvm");
const full_adder = @import("full_adder.zig");
const codegen_mod = @import("codegen.zig");

/// emptyImports is an ImportMap with no entries: compiling a source that
/// imports anything fails with error.ImportNotFound.
fn emptyImports() compiler_mod.ImportMap {
    return compiler_mod.ImportMap.init(std.testing.allocator);
}

/// test_eval backs every in-process compiler MVM in this file. It is
/// stateless and lives for the test process, so the erased handles taken from
/// it never dangle.
var test_eval: spore.LocalEval = .{};

/// testMvm returns the compiler MVM the tests constant-fold through.
fn testMvm() compiler_mod.MVM {
    return test_eval.mvm();
}

/// emptyPackage is a compiled package with no exported symbols, for import
/// bindings whose symbols the test never reads.
fn emptyPackage(io: std.Io, wo: stores.WO) !spore.Package {
    return .{
        .ns = try zmyc.marshal([]myccanon.NSEntry, io, wo, &.{}),
        .files = try zmyc.marshal([]spore.Package.SourceFile, io, wo, &.{}),
    };
}

/// compileSource compiles a single-file package, writing diagnostics into
/// `diags` (owned by the caller, which must keep the `store` alive).
fn compileSource(store: *stores.Mem, diags: *spore.Diagnostics, source: []const u8) !spore.Package {
    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, emptyImports(), testMvm());
    defer compiler.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents = source }};
    const out = compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..], .{}, diags);
    return out;
}

/// evalScript compiles `source` as a single-file script through a Session and
/// evaluates the package into the Zig type `T`: a package with a main entry is
/// evaluated as T, otherwise a config-shaped T (an annotated Distinct Struct)
/// is assembled from its exported fields. A script whose value needs VM
/// lowering that is not implemented yet skips the test.
fn evalScript(store: *stores.Mem, diags: *spore.Diagnostics, comptime T: type, source: []const u8) !T {
    var session = try spore.Session.init(std.testing.allocator, &.{}, .{ .store = store.rw() });
    defer session.deinit();
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const pkg = session.buildScript(T, diags, io, alloc, source) catch |err| switch (err) {
        error.NotImplemented => return error.SkipZigTest,
        else => |e| return e,
    };
    if (try pkg.hasMain(io, alloc, store.ro())) {
        return spore.packageMain(T, diags, io, alloc, alloc, store.ro(), store.wo(), pkg) catch |err| switch (err) {
            error.NotImplemented => return error.SkipZigTest,
            else => |e| return e,
        };
    }
    return try spore.packageAsStruct(T, diags, io, alloc, alloc, store.ro(), pkg);
}

/// compileFiles compiles a multi-file package, writing diagnostics into
/// `diags` (owned by the caller, which must keep the `store` alive).
fn compileFiles(store: *stores.Mem, diags: *spore.Diagnostics, files: []const spore.File) !spore.Package {
    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, emptyImports(), testMvm());
    defer compiler.deinit();
    return compiler.compile(std.testing.io, store.wo(), store.ro(), files, .{}, diags);
}

fn fresh() struct { store: stores.Mem, diags: spore.Diagnostics, allocator: std.mem.Allocator } {
    const allocator = std.testing.allocator;
    return .{
        .store = stores.Mem.init(allocator),
        .diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator)),
        .allocator = allocator,
    };
}

fn compileOk(source: []const u8) !struct { store: stores.Mem, diags: spore.Diagnostics, output: spore.Package } {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    errdefer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    errdefer diags.deinit();
    const output = try compileSource(&store, &diags, source);
    return .{ .store = store, .diags = diags, .output = output };
}

test "compiler empty package" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();
    const files: [0]spore.File = .{};
    var compiler = try compiler_mod.Compiler.init(allocator, compiler_mod.preamble, emptyImports(), testMvm());
    defer compiler.deinit();
    const output = try compiler.compile(std.testing.io, store.wo(), store.ro(), files[0..], .{}, &diags);

    try std.testing.expectEqual(@as(usize, 0), diags.count());
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "a literal at top level becomes the package's main" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "42");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    // The literal is the single unassigned expression, stored under "".
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
    _ = try output.main(std.testing.io, std.testing.allocator, d.store.ro());
}

test "compiler import binding" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    var imports = compiler_mod.ImportMap.init(std.testing.allocator);
    defer imports.deinit();
    try imports.put("foo/path", try emptyPackage(std.testing.io, d.store.wo()));

    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, imports, testMvm());
    defer compiler.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents = "foo = (#import \"foo/path\")\n" }};
    const output = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], .{}, &d.diags);

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "compiler rejects a duplicate import binding" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    var imports = compiler_mod.ImportMap.init(std.testing.allocator);
    defer imports.deinit();
    try imports.put("foo", try emptyPackage(std.testing.io, d.store.wo()));

    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, imports, testMvm());
    defer compiler.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents = "foo = (#import \"foo\")\nfoo = (#import \"bar\")\n" }};
    _ = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], .{}, &d.diags);

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
}

test "compiler rejects a def that collides with a package binding" {
    // Def before import, and import before def: both are duplicate symbols.
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".foo = 1\nfoo = (#import \"foo\")\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());

    var d2 = fresh();
    defer d2.store.deinit();
    defer d2.diags.deinit();
    _ = try compileSource(&d2.store, &d2.diags, "foo = (#import \"foo\")\n.foo = 1\n");
    try std.testing.expectEqual(@as(usize, 1), d2.diags.count());
}

test "compiler rejects a malformed import" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // More than one path.
    _ = try compileSource(&d.store, &d.diags, "foo = (#import \"a\" \"b\")\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());

    var d2 = fresh();
    defer d2.store.deinit();
    defer d2.diags.deinit();
    // A non-String path.
    _ = try compileSource(&d2.store, &d2.diags, "foo = (#import 5)\n");
    try std.testing.expectEqual(@as(usize, 1), d2.diags.count());
}

test "compiler rejects the old bare import directive" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Unassigned imports are no longer directives; this is an unknown
    // directive and must not become the package's main.
    const output = try compileSource(&d.store, &d.diags, "(#import \"foo\")\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectError(error.NoMain, output.main(std.testing.io, std.testing.allocator, d.store.ro()));
}

test "stdlib strings compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const files: [0]spore.File = .{};
    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, emptyImports(), testMvm());
    defer compiler.deinit();
    const output = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], .{}, &d.diags);

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "a package without an unassigned expression has no main" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".x = 1\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectError(error.NoMain, output.main(std.testing.io, std.testing.allocator, d.store.ro()));
}

test "a lambda-valued def with a trailing expression sets main to a Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".entry = \\() B8 {42}\nentry\n");
    const init = try output.main(std.testing.io, std.testing.allocator, d.store.ro());
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "a literal unassigned expression is stored as main as-is" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "\"hello\"\n");
    const init = try output.main(std.testing.io, std.testing.allocator, d.store.ro());
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    // No wrapping: the entrypoint is the string itself, not a Proc.
    try std.testing.expect(init._type.type2.code != .PROC);
}

test "an unassigned expression with an undefined symbol records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    try std.testing.expectError(error.CompileFailed, compileSource(&d.store, &d.diags, "missing\n"));

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("undefined symbol 'missing'", d.diags.items.items[0].msg);
}

test "a constrained export that does not conform records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();

    const at = try zmyc.deriveAnyType(u8, std.testing.io, d.store.wo());
    const expected = compiler_mod.Expected{ .entries = &.{.{ .name = "x", .ty = at }} };
    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, emptyImports(), testMvm());
    defer compiler.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents = ".x = 300\n" }};
    _ = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], expected, &d.diags);

    // 300 does not fit B8, so the constrained export fails to compile.
    try std.testing.expect(d.diags.count() > 0);
}

test "a constrained export coerces its literal to the expected type" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();

    const at = try zmyc.deriveAnyType(u8, std.testing.io, d.store.wo());
    const expected = compiler_mod.Expected{ .entries = &.{.{ .name = "x", .ty = at }} };
    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, emptyImports(), testMvm());
    defer compiler.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents = ".x = 7\n" }};
    const pkg = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], expected, &d.diags);
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());

    // The constrained entry carries the expected descriptor, so it unwraps
    // as a u8 rather than the natural Array[Bit, 3].
    const av = (try myccanon.nsGet(std.testing.io, std.testing.allocator, d.store.ro(), pkg.ns, "x")) orelse return error.MissingExport;
    _ = try zmyc.unwrapAnyValue(u8, std.testing.io, std.testing.allocator, d.store.ro(), av);
}

test "a single-argument main's in is the argument's type, not a #Product" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // mvm.apply hands main its marshalled argument as the whole input, so a
    // one-parameter lambda's entrypoint input is the parameter cell itself.
    const output = try compileSource(&d.store, &d.diags, ".f = \\(x: B32) B32 {x}\nf\n");
    const init = try output.main(std.testing.io, std.testing.allocator, d.store.ro());
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(.PROC, init._type.type2.code);

    var ht = try myc.ManagedType.init(std.testing.io, std.testing.allocator, d.store.ro(), init._type);
    defer ht.deinit();
    const in_at = ht.x.proc.in;
    var in_ht = try myc.ManagedType.init(std.testing.io, std.testing.allocator, d.store.ro(), in_at);
    defer in_ht.deinit();
    // The in must be B32 (Array[Bit, 32]) directly — not Product[B32].
    try std.testing.expect(in_ht.x == .array);
    try std.testing.expectEqual(@as(u32, 32), in_ht.x.array.len);
}

test "a multi-parameter lambda unassigned expression is a Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".add = \\(a: B32, b: B32) B32 {42}\nadd\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    const init = try output.main(std.testing.io, std.testing.allocator, d.store.ro());
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "two unassigned expressions records an AmbiguousMain diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    try std.testing.expectError(error.CompileFailed, compileSource(&d.store, &d.diags, "1\n2\n"));

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("more than one expression could be the package's main; the compiler doesn't know which one to use", d.diags.items.items[0].msg);
}

test "unassigned expressions in two files records an AmbiguousMain diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "1\n" },
        .{ .name = "b.sp", .contents = "2\n" },
    };
    try std.testing.expectError(error.CompileFailed, compileFiles(&d.store, &d.diags, files[0..]));

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("more than one expression could be the package's main; the compiler doesn't know which one to use", d.diags.items.items[0].msg);
}

test "an inline lambda sets main to a #Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The lambda is compiled in place: main is a Proc whose input is the
    // single parameter's type directly (mvm.apply hands main its marshalled
    // argument as the whole input).
    const output = try compileSource(&d.store, &d.diags, "\\(x: B32) B32 {x}\n");
    const init = try output.main(std.testing.io, std.testing.allocator, d.store.ro());
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(.PROC, init._type.type2.code);

    var ht = try myc.ManagedType.init(std.testing.io, std.testing.allocator, d.store.ro(), init._type);
    defer ht.deinit();
    const in_at = ht.x.proc.in;
    var in_ht = try myc.ManagedType.init(std.testing.io, std.testing.allocator, d.store.ro(), in_at);
    defer in_ht.deinit();
    try std.testing.expect(in_ht.x == .array);
    try std.testing.expectEqual(@as(u32, 32), in_ht.x.array.len);
}

test "an inline zero-parameter lambda sets main" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "\\() Unit {42}\n");
    const init = try output.main(std.testing.io, std.testing.allocator, d.store.ro());
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "an inline lambda sets main" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "\\(x: B8) B8 {x}\n");
    const init = try output.main(std.testing.io, std.testing.allocator, d.store.ro());
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "an inline two-parameter lambda is a Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "\\(a: B8, b: B8) B8 {a}\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    const init = try output.main(std.testing.io, std.testing.allocator, d.store.ro());
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "an inline main body referencing an undefined symbol records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "\\() Unit {missing}\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("undefined symbol 'missing'", d.diags.items.items[0].msg);
    _ = output;
}

test "the #main directive was removed" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, "(#main \\() Unit {42})\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("the #main directive was removed; a package's main is its single unassigned expression", d.diags.items.items[0].msg);
}

test "def with an assignment body compiles to a #Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B8 { x = (B8 42) x }\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a body with an undefined symbol records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B8 { x = (B8 42) missing x }\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("undefined symbol 'missing'", d.diags.items.items[0].msg);
    // The failed body is recorded but the def is still recovered into the
    // package.
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "an assignment binds into the lambda body's scope" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B8 { x = (B8 42) x }\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "an assignment shadows a parameter" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\(a: B8) B8 { a = (B8 7) a }\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "an assignment can rebind a name" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B8 { x = (B8 1) x = (B8 2) x }\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a body of only assignments records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B8 { x = 42 }\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a body must contain a final expression", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "a body ending in a unit expression compiles for a Unit lambda" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() Unit { _ = 42 {} }\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "an assignment with an undefined symbol in the value records diags" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B8 { x = missing x }\n");

    // The value `missing` is undefined, and because the binding never
    // succeeded the later reference to `x` is undefined too. Both name the
    // symbol.
    try std.testing.expectEqual(@as(usize, 2), d.diags.count());
    try std.testing.expectEqualStrings("undefined symbol 'missing'", d.diags.items.items[0].msg);
    try std.testing.expectEqualStrings("undefined symbol 'x'", d.diags.items.items[1].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "an unknown #prim at the head of an SExpr records a semantic diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B8 {(#bogus 42)}\n");

    // `#bogus` parses fine; the compiler rejects it as a semantic error.
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("no such primitive", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "multi-error recovery collects independent failing defs" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".good = \\() B8 {42}\n" ++
        ".bad1 = \\() B8 {missing1}\n" ++
        ".bad2 = \\() B8 {missing2}\n" ++
        ".bad3 = \\() B8 {missing3}\n");

    // Three independent failures; each failed body is recorded while the
    // def itself is recovered, so all four defs reach the package. Each
    // diagnostic names its own symbol (missing1/2/3).
    try std.testing.expectEqual(@as(usize, 3), d.diags.count());
    for (d.diags.items.items, 1..) |dg, i| {
        const want = try std.fmt.allocPrint(std.testing.allocator, "undefined symbol 'missing{d}'", .{i});
        defer std.testing.allocator.free(want);
        try std.testing.expectEqualStrings(want, dg.msg);
    }
    try std.testing.expectEqual(@as(usize, 4), output.ns.len);
}

test "lambda body records multiple independent errors" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() Unit {missing1 missing2}\n");

    // Two independent undefined-symbol errors in the same lambda body, each
    // naming its symbol.
    try std.testing.expectEqual(@as(usize, 2), d.diags.count());
    try std.testing.expectEqualStrings("undefined symbol 'missing1'", d.diags.items.items[0].msg);
    try std.testing.expectEqualStrings("undefined symbol 'missing2'", d.diags.items.items[1].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "def with a lambda value compiles to a #Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() Unit {42}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a lambda that closes over a variable compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\(x: B32) B32 {\\(y: B8) AnyValue {(#anyValue (#concat x y))} 42}\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a lambda with no captures compiles to a proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Nothing outside the inner lambda is referenced, so the auto rule
    // compiles a plain proc.
    const output = try compileSource(&d.store, &d.diags, ".f = \\(x: B32) B32 {\\() Unit {42} 42}\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a lambda's own assignments do not force a closure" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // x is bound by the lambda's own assignment, so the body closes over
    // nothing.
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B8 { _ = \\() B8 { x = (B8 1) x } 42 }\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a lambda-defined def with a trailing expression sets main to a #Proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() Unit {42}\nf\n");
    const init = try output.main(std.testing.io, std.testing.allocator, d.store.ro());
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "a multi-parameter lambda-defined def with a trailing expression sets main" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".add = \\(a: B32, b: B32) B64 {(#concat a b)}\nadd\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    const init = try output.main(std.testing.io, std.testing.allocator, d.store.ro());
    try std.testing.expectEqual(.PROC, init._type.type2.code);
}

test "lambda return type constrains the body's expected type" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The body emits a 7 at the declared B8 width; 7 fits, so it compiles.
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B8 {7}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "a bare-expression lambda body compiles and applies" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const v = try evalScript(&d.store, &d.diags, u8, ".f = \\(x: B8) B8 x\n(f 7)\n");
    try std.testing.expectEqual(@as(u8, 7), v);
}

test "a bare-expression lambda body may call another proc" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const v = try evalScript(&d.store, &d.diags, u8, ".f = \\() B8 {42}\n.g = \\() B8 (f)\n(g)\n");
    try std.testing.expectEqual(@as(u8, 42), v);
}

test "a bare-expression lambda body is checked against the return type" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = compileSource(&d.store, &d.diags, ".f = \\() B8 \"nope\"\n") catch {};
    try std.testing.expect(d.diags.count() > 0);
}

test "lambda return type rejects an out-of-range body" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B8 {300}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
    // The def is recovered: the failed body is recorded but the definition
    // still exists so the rest of the package compiles.
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "lambda return type rejects an untyped parameter body" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A lambda whose body is a parameter can't be proven to be a B8 bit
    // string, so the expected type cannot be satisfied.
    const output = try compileSource(&d.store, &d.diags, ".f = \\(x: AnyValue) B8 {x}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "add on two B32 parameters compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\(a: B32, b: B32) B32 {(#add a b)}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "add on unequal widths records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\(a: B32, b: B16) B32 {(#add a b)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("add requires two equally-sized #Array[#Bit, n] arguments", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "add on an untyped parameter records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\(a: B32, b: AnyValue) B32 {(#add a b)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("add requires two equally-sized #Array[#Bit, n] arguments", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "add on an unsupported equal width records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\(a: B16, b: B16) B16 {(#add a b)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("add currently supports only #Array[#Bit, 32]", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "add on short literal operands succeeds (widened to B32)" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Literal operands are widened to B32 by head-driven inference, so
    // (add 1 2) compiles as adding two 32-bit values.
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B32 {(#add 1 2)}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed product literal widens numbers to field widths" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A Product value is a positional tuple (or a numeric-keyed table); the
    // fields widen to their declared widths.
    _ = try compileSource(&d.store, &d.diags, ".f = \\() (#Product B8 B16) {((#Product B8 B16) {7, 300})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "macro definition is dropped from package output" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A `#fnr` definition has no runtime representation, so it must not
    // appear in the package's namespace.
    const output = try compileSource(&d.store, &d.diags, ".Maybe = (#fnr (elem) (#Sum elem Unit))\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "def value expands a macro" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A def value that is a macro call expands the Box macro to the
    // `((#Product B8 B16) {3, 4})` type application.
    // The macro itself stays out of the namespace; only the alias remains.
    const output = try compileSource(&d.store, &d.diags, ".Box = (#fnr (a b) (#Product a b))\n.MyBox = ((Box B8 B16) {3, 4})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "proc call with B32 param infers literal width" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The literal 5 is widened to B32 to match the declared param type.
    // This test verifies the compiler accepts the widened literal.
    _ = try compileSource(&d.store, &d.diags, ".id = \\(x: B32) B32 {x}\n.f = \\() B32 {(id 5)}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "B64 number literals above 32 bits compile" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Values wider than a word emit at 64 bits, both as a bare literal widened
    // by the expected type and as an explicit (B64 v) constant, so u64-valued
    // fields are settable from Spore.
    _ = try compileSource(&d.store, &d.diags, ".f = \\() B64 {4294967296}\n.g = \\() B64 {(B64 8589934592)}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "number literals with underscores compile" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The AST keeps a number literal's source text, so the compiler must
    // ignore `_` separators before parsing the integer value.
    _ = try compileSource(&d.store, &d.diags, ".f = \\() B32 {1_000_000}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "radix-prefixed number literals compile" {
    var r = Runner.init();
    defer r.deinit();

    // The parser lexes the radix prefix and the compiler parses the value in
    // the named radix, so 0b101010, 0x2A, and 0o52 all mean 42.
    const args = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 0));

    const bin = try r.compileSymbol(".f = \\() B8 {0b101010}\n", "f");
    try expectValue(&r, try r.runProc(bin, args), u8, @as(u8, 42));

    const hex = try r.compileSymbol(".f = \\() B8 {0x2A}\n", "f");
    try expectValue(&r, try r.runProc(hex, args), u8, @as(u8, 42));

    const octal = try r.compileSymbol(".f = \\() B8 {0o52}\n", "f");
    try expectValue(&r, try r.runProc(octal, args), u8, @as(u8, 42));
}

test "preamble macro is available globally" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The preamble defines `Maybe` as a macro; it can be called without a local
    // definition. The macro itself stays out of the namespace; only the `Unit`
    // value and the `MyMaybe` value remain.
    const output = try compileSource(&d.store, &d.diags, ".Unit = (#Product)\n.MyMaybe = ((Maybe B8) {.just = (B8 3)})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 2), output.ns.len);
}

test "macro called with wrong arity records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".Maybe = (#fnr (elem) (#Sum elem Unit))\n.Bad = (Maybe B8 B16)\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("macro called with the wrong number of arguments", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "#fnr with a non-symbol parameter records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".Bad = (#fnr (42) 1)\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("fnr parameters must be a list of symbols", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "#fnr definition must take exactly two arguments" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".Bad = (#fnr (a))\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("#fnr takes a parameter list and a template body", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "def with a #Struct type value compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A Struct type def is a structural type alias, so it compiles and enters
    // the namespace like any other type reference.
    const output = try compileSource(&d.store, &d.diags, ".Point = (#Struct {.x = B8 .y = B16})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed struct literal compiles order-independently" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The value names the fields out of declaration order; the compiler must
    // reorder them by the StructDesc name->index map.
    const output = try compileSource(&d.store, &d.diags, ".f = \\() Unit {((#Struct {.x = B8 .y = B16}) {.y = 300 .x = 7})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed struct literal names an unknown field" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() Unit {((#Struct {.x = B8 .y = B16}) {.z = 7 .y = 8})}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed struct literal duplicates a field" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() Unit {((#Struct {.x = B8 .y = B16}) {.x = 7 .x = 8})}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("struct literal names a field more than once", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed struct literal omits a field" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() Unit {((#Struct {.x = B8 .y = B16}) {.x = 7})}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("struct value body does not export a declared field", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "struct type alias resolves in typed" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A named Struct type, referenced through an alias, still resolves to the
    // struct layout so the typed literal is name-checked and reordered.
    const output = try compileSource(&d.store, &d.diags, ".Point = (#Struct {.x = B8 .y = B16})\n" ++
        ".P = Point\n" ++
        ".f = \\() X {(P {.y = 300 .x = 7})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 3), output.ns.len);
}

test "def with a #TaggedUnion type value compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".Shape = (#TaggedUnion {.circle = B16 .square = B32})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed tagged union literal names an undeclared case" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() Unit {((#TaggedUnion {.a = B8 .b = B16}) {.z = 7})}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed tagged union literal must name exactly one case" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Two named cases in the value is an error: a union literal selects one.
    const output = try compileSource(&d.store, &d.diags, ".f = \\() () {((#TaggedUnion {.a = B8 .b = B16}) {.a = 7 .b = 8})}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a tagged union literal must name exactly one case", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed tagged union with a non-table value is rejected" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() () {((#TaggedUnion {.a = B8}) 7)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a tagged union value is a body whose single export names the active case: {.case = value}", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "typed tagged union supports a case with a runtime width" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // String has no statically-known width at the sum's layout level, but the
    // literal is laid out from its runtime size (like bare Sums).
    const output = try compileSource(&d.store, &d.diags, ".f = \\() () {((#TaggedUnion {.s = String}) {.s = \"hi\"})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "enum tuple values name variants by index" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".F = (#Enum 2 {A, B, C})\n" ++
        ".S = (#Struct {.f = F})\n" ++
        ".g = \\() S {{.f = F.C}}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 3), output.ns.len);
}

test "enum table values are explicit" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".F = (#Enum 3 {A: 0, B: 5})\n" ++
        ".g = \\() F {F.B}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 2), output.ns.len);
}

test "enum single-symbol tuple names a variant" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".F = (#Enum 1 {ONLY})\n" ++
        ".g = \\() F {F.ONLY}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 2), output.ns.len);
}

test "enum literal with an unknown name records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".F = (#Enum 1 {A, B})\n" ++
        ".g = \\() F {F.C}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("not an allowed enum value", d.diags.items.items[0].msg);
    _ = output;
}

test "enum value out of range records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".F = (#Enum 2 {A: 4, B: 0})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
}

test "enum with more variants than the width allows records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".F = (#Enum 1 {A, B, C})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
}

test "enum width must be a number" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".F = (#Enum x {A})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
}

test "the lowercase #enum spelling is rejected" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".F = (#enum 2 {a, b})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
}

test "enum value compiles to its base bits" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".F = (#Enum 2 {A, B, C})\n.f = \\() F {F.C}\n", "f");
    const args = try myc.AnyValue.init(myc.Product(&.{}), r.io(), r.wo(), .{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    try std.testing.expectEqual(myc.TypeCode.DISTINCT, result._type.type2.code);
    const d = try myc.load(myc.DistinctType, r.io(), r.ro(), .{ .cid = result._type.ref.cid });
    try std.testing.expect(try myccanon.isEnum(r.io(), std.testing.allocator, r.ro(), d));

    // c's value is its index, 2, in a 2-bit base.
    var buf: [1]u8 = .{0};
    const n = try r.ro().get(r.io(), result.ref.cid, &buf);
    try std.testing.expect(n >= 1);
    try std.testing.expectEqual(@as(u8, 2), buf[0] & 0b11);
}

test "typed tagged union alias resolves in typed" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".Shape = (#TaggedUnion {.c = B8 .s = B32})\n" ++
        ".S = Shape\n" ++
        ".f = \\() () {(S {.c = 7})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 3), output.ns.len);
}

test "call syntax on a list rejects assignment" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\(l: (#List Byte)) AnyValue {(l 0 7)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("lists support only access; slot assignment is array-only", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "dot syntax rejects an unknown struct field" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".S = (#Struct {.a = B8})\n.f = \\(x: S) AnyValue {x.c}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("struct literal names an undeclared field", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 2), output.ns.len);
}

test "dot syntax rejects an unknown union case" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".U = (#TaggedUnion {.n = B8})\n.f = \\(x: U) AnyValue {x.c}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a tagged union literal names an undeclared case", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 2), output.ns.len);
}

test "call syntax requires a B32 index" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A B8-typed index is not a usize: the access does not compile.
    const output = try compileSource(&d.store, &d.diags, ".f = \\(xs: (#Array #Bit 8), i: B8) AnyValue {(xs i)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "call syntax rejects a product index out of range" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\(p: (#Product B8 B32)) AnyValue {(p 2)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("FieldOutOfRange", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "product call syntax requires a static index" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A product's result type is the indexed field's type, so the index must
    // be statically known; a computed B32 index is an error.
    const output = try compileSource(&d.store, &d.diags, ".f = \\(p: (#Product B8 B8), i: B32) AnyValue {(p (#add i i))}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a product or sum field index must be statically known", d.diags.items.items[0].msg);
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
    _ = try compileSource(&d.store, &d.diags, ".f = \\() (#Product (#List String) B8) {((#Product (#List String) B8) {[\"hi\", \"yo\"], 42})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "typed product literal with empty list field" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Empty list in a product field: for(1..0) overflowed usize with -1 in
    // compileListLiteral before Bug 2 fix.
    _ = try compileSource(&d.store, &d.diags, ".f = \\() (#Product (#List String)) {((#Product (#List String)) {[],})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "typed product literal with nested list-of-product and empty list" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".Mount = (#Struct {.dst = String .src = B8})\n" ++
        ".f = \\() (#Product (#List Mount)) {((#Product (#List Mount)) {[],})}\n");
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
    _ = try compileSource(&d.store, &d.diags, ".Mount = (#Struct {.dst = String .src = B8})\n" ++
        ".mkMount = \\(d : String) Mount { {.dst = d .src = 1} }\n" ++
        ".f = \\() (#Product (#List Mount)) {((#Product (#List Mount)) {[(mkMount \"/a\"), (mkMount \"/b\")],})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "zero-argument proc call" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A proc with no parameters is applied with no arguments: before the fix,
    // compileApply rejected any call with fewer than one argument.
    _ = try compileSource(&d.store, &d.diags, ".zero = \\() B8 { 7 }\n" ++
        ".f = \\() AnyValue { (#anyValue (zero)) }\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "a call argument whose static type disagrees with the callee's declared parameter type is rejected" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // g declares a 3-parameter input Product[B8, B8, B16], but f's call passes
    // three B8 cells: the strict descriptor-driven matching rejects the last
    // argument's static type (B8 vs the declared B16) at compile time.
    _ = try compileSource(&d.store, &d.diags, ".g = \\(a: B8, b: B8, c: B16) B8 {a}\n" ++
        ".f = \\() AnyValue {(g (B8 1) (B8 2) (B8 3))}\n");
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
    _ = try compileSource(&d.store, &d.diags, ".f = \\() AnyValue { (#anyValue @1111111111111111111111111111111111111111111111111111111111111111) }\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "cid literal coerces to a typed ref" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // In a #Ref position a CID literal coerces to the typed reference.
    _ = try compileSource(&d.store, &d.diags, ".f = \\() (#Product (#Ref String)) {((#Product (#Ref String)) {@0000000000000000000000000000000000000000000000000000000000000000,})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "cid literal as a list element of typed refs" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A list of (#Ref String) whose elements are CID literals, exercising the
    // coercion through compileListLiteral's element typing.
    _ = try compileSource(&d.store, &d.diags, ".f = \\() (#Product (#List (#Ref String))) {((#Product (#List (#Ref String))) {[@1111111111111111111111111111111111111111111111111111111111111111, @2222222222222222222222222222222222222222222222222222222222222222],})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "cid literal coerces to a 256-bit #Array[#Bit]" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // In a (Array Bit 256) position (a B256 hash field) a CID literal types
    // the constant directly as that bit array.
    _ = try compileSource(&d.store, &d.diags, ".f = \\() (#Product (#Array #Bit 256)) {((#Product (#Array #Bit 256)) {@0000000000000000000000000000000000000000000000000000000000000000,})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "cid literal coerces to a B256 parameter" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A CID literal passed into a B256-typed parameter (the preamble alias for
    // Array[Bit, 256]) coerces to the 256-bit array.
    _ = try compileSource(&d.store, &d.diags, ".f = \\(h: B256) AnyValue {(#anyValue ((#Product B256) {h,}))}\n.g = \\() AnyValue {(#anyValue (f @1111111111111111111111111111111111111111111111111111111111111111))}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

/// smallStringSource defines the SmallString type (the plain Product of 31
/// inline bytes, a 5-bit length, and 3 pad bits) and returns it applied to
/// `literal`.
fn smallStringSource(comptime literal: []const u8) []const u8 {
    return ".SS = (#Product (#Array Byte 31) (#Array Bit 5) (#Array Bit 3))\n" ++
        "(SS \"" ++ literal ++ "\")\n";
}

test "SmallString literal packs its bytes inline" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const v = try evalScript(&d.store, &d.diags, myccanon.MycSmallString, smallStringSource("want.pick"));
    const bytes = std.mem.asBytes(&v);
    // Bytes 0..9 are the literal, byte 31 is the length, the middle is zero.
    try std.testing.expectEqualStrings("want.pick", bytes[0..9]);
    try std.testing.expectEqual(@as(u8, 9), bytes[31]);
    for (bytes[9..31]) |b| try std.testing.expectEqual(@as(u8, 0), b);
}

test "a top-level SmallString typed constant compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".SS = (#Product (#Array Byte 31) (#Array Bit 5) (#Array Bit 3))\n.s = (SS \"abc\")\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "SmallString literal over 31 bytes records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = evalScript(&d.store, &d.diags, myccanon.MycSmallString, smallStringSource("01234567890123456789012345678901")) catch {};
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a SmallString literal must be at most 31 bytes", d.diags.items.items[0].msg);
}

/// Runner owns the store that everything is compiled into and run against,
/// so the compiled Proc blob and the input args are all readable by the VM.
const Runner = struct {
    store: stores.Mem,
    /// last_ask_token is the port token of the most recent ASK served by
    /// runProcWith.
    last_ask_token: u256 = 0,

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

    /// compilePackage compiles a single-file package, writing diagnostics
    /// into `diags`.
    fn compilePackage(self: *Runner, source: []const u8, diags: *spore.Diagnostics) !spore.Package {
        var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, emptyImports(), testMvm());
        defer compiler.deinit();

        const files = [_]spore.File{.{ .name = "a.sp", .contents = source }};
        return compiler.compile(self.io(), self.wo(), self.ro(), files[0..], .{}, diags);
    }

    /// compileSymbol compiles a single-file package and returns the AnyValue
    /// for the symbol `name` in the package namespace, requiring the compile
    /// to be clean (no diagnostics).
    fn compileSymbol(self: *Runner, source: []const u8, name: []const u8) !myc.AnyValue {
        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
        defer diags.deinit();
        const pkg = try self.compilePackage(source, &diags);
        try std.testing.expectEqual(@as(usize, 0), diags.count());

        const entries = try zmyc.unmarshal([]myccanon.NSEntry, std.testing.allocator, self.io(), self.ro(), pkg.ns);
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
        return self.applyWrapped(proc_value, args) catch |err| switch (err) {
            error.NotImplemented => error.SkipZigTest,
            else => |e| e,
        };
    }

    /// applyWrapped wraps the concrete Proc value in a Proc[AnyValue,
    /// AnyValue] adapter (baking its declared in/out types into the program)
    /// and applies it, so doApply needs no VM-side dynamic typing.
    fn applyWrapped(self: *Runner, proc_value: myc.AnyValue, args: myc.AnyValue) !myc.AnyValue {
        const wrapper = try codegen_mod.wrapAnyValue(self.ro(), self.io(), self.wo(), std.testing.allocator, proc_value, args._type);
        const proc = myc.Proc(myc.AnyValue, myc.AnyValue){ .prog = wrapper };
        return mvm.doApply(myc.AnyValue, myc.AnyValue, self.io(), std.testing.allocator, self.ro(), self.wo(), proc, args);
    }

    /// runProcSync is runProc; the new VM posts results into the Runner's
    /// store directly, so there is no separate sync step.
    fn runProcSync(self: *Runner, proc_value: myc.AnyValue, args: myc.AnyValue) !myc.AnyValue {
        return self.applyWrapped(proc_value, args) catch |err| switch (err) {
            error.NotImplemented => error.SkipZigTest,
            else => |e| e,
        };
    }

    // runProcWith applies the compiled Proc value like runProc, servicing ASK
    // requests through the typed handler `ioh` until the program halts. The
    // port token of each request is recorded in last_ask_token.
    fn runProcWith(
        self: *Runner,
        proc_value: myc.AnyValue,
        args: myc.AnyValue,
        comptime Motor: type,
        comptime Sensor: type,
        ioh: mvm.VM.IO(Motor, Sensor),
    ) !myc.AnyValue {
        return self.applyWrappedWith(proc_value, args, Motor, Sensor, ioh) catch |err| switch (err) {
            error.NotImplemented => error.SkipZigTest,
            else => |e| e,
        };
    }

    /// applyWrappedWith wraps the concrete Proc value in a Proc[AnyValue,
    /// AnyValue] adapter and runs it, serving IO with `ioh`.
    fn applyWrappedWith(
        self: *Runner,
        proc_value: myc.AnyValue,
        args: myc.AnyValue,
        comptime Motor: type,
        comptime Sensor: type,
        ioh: mvm.VM.IO(Motor, Sensor),
    ) !myc.AnyValue {
        const wrapper = try codegen_mod.wrapAnyValue(self.ro(), self.io(), self.wo(), std.testing.allocator, proc_value, args._type);
        const proc = myc.Proc(myc.AnyValue, myc.AnyValue){ .prog = wrapper };

        var s = stores.OverlayROWO{ .src = self.ro(), .dst = self.wo() };
        var d = try mvm.Domain.init(self.io(), std.testing.allocator, s.rw());
        defer d.deinit();
        var vm = mvm.VM.init(d, std.testing.allocator, s.rw());
        defer vm.deinit();
        try vm.setApply(myc.AnyValue, myc.AnyValue, proc, args);

        const budget = mvm.Cost{ .steps = std.math.maxInt(u64) };
        while (true) {
            try vm.run(self.io(), budget);
            if (vm.status != .IO) break;
            self.last_ask_token = vm.io_state.wait_on;
            try vm.serveIOTyped(Motor, Sensor, ioh);
        }
        return vm.output(myc.AnyValue);
    }

    /// applyWrappedFault applies the compiled Proc value like applyWrapped,
    /// but returns the VM's fault payload (the AnyValue a `#panic`/`#check`
    /// faulted with) instead of the output. Null means the program halted
    /// normally. The program is expected not to ask the host anything.
    fn applyWrappedFault(self: *Runner, proc_value: myc.AnyValue, args: myc.AnyValue) !?myc.AnyValue {
        const wrapper = try codegen_mod.wrapAnyValue(self.ro(), self.io(), self.wo(), std.testing.allocator, proc_value, args._type);
        const proc = myc.Proc(myc.AnyValue, myc.AnyValue){ .prog = wrapper };

        var s = stores.OverlayROWO{ .src = self.ro(), .dst = self.wo() };
        var d = try mvm.Domain.init(self.io(), std.testing.allocator, s.rw());
        defer d.deinit();
        var vm = mvm.VM.init(d, std.testing.allocator, s.rw());
        defer vm.deinit();
        try vm.setApply(myc.AnyValue, myc.AnyValue, proc, args);

        const budget = mvm.Cost{ .steps = std.math.maxInt(u64) };
        while (true) {
            try vm.run(self.io(), budget);
            if (vm.status != .IO) break;
            return error.UnexpectedIO;
        }
        return vm.fault;
    }
};

/// expectValue asserts that a VM result is content-identical to the value
/// produced by marshaling `x` of comptime type `T` (both type and data).
/// unwrapErased unwraps a value returned by a proc declared to return
/// AnyValue: the erased cell's bytes are themselves an AnyValue (a Ref to the
/// value bytes tagged with the value's real type descriptor). A concretely
/// typed value is returned unchanged.
fn unwrapErased(r: *Runner, result: myc.AnyValue) !myc.AnyValue {
    if (result._type.type2 == myc.Type2.AnyValue) {
        return try myc.load(myc.AnyValue, r.io(), r.ro(), result.ref.cast(myc.AnyValue));
    }
    return result;
}

fn expectValue(r: *Runner, result: myc.AnyValue, comptime T: type, x: T) !void {
    // Under the corrected semantics a value returned by a proc declared to
    // return AnyValue is a real erased AnyValue cell (the value bytes tagged
    // with their type descriptor). Tests that assert value semantics unwrap
    // the cell first; a concretely-typed result is compared directly.
    const res = try unwrapErased(r, result);
    const want = try myc.AnyValue.init(T, r.io(), r.wo(), x);
    try std.testing.expectEqual(want._type.ref.cid, res._type.ref.cid);
    try std.testing.expectEqual(want._type.type2.code, res._type.type2.code);
    try std.testing.expectEqual(want.ref.cid, res.ref.cid);
}

test "def with a lambda compiles to a #Proc that returns its input" {
    var r = Runner.init();
    defer r.deinit();

    // A bare lambda with no enclosing scope to close over compiles to a
    // plain proc: its input is In itself, with no closure-context first
    // parameter.
    const proc_value = try r.compileSymbol(".id = \\(x: B32) B32 {x}\n", "id");

    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 0xCAFEBABE));

    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 0xCAFEBABE));
}

test "a lambda can call a plain proc" {
    var r = Runner.init();
    defer r.deinit();

    // id is a plain proc (a bare lambda that closes over nothing); f calls it.
    const proc_value = try r.compileSymbol(".id = \\(x: B32) B32 {x}\n.f = \\(y: B32) B32 {(id y)}\n", "f");

    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 0xDEADBEEF));
    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 0xDEADBEEF));
}

test "a lambda that closes over an enclosing variable compiles to a closure value" {
    var r = Runner.init();
    defer r.deinit();

    // f returns a lambda that references f's parameter x, so the result is a
    // closure value: a Distinct over Product[Ctx, Proc].
    const proc_value = try r.compileSymbol(".f = \\(x: B32) AnyValue {(#anyValue \\(y: B32) B64 {(#concat x y)})}\n", "f");

    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 7));
    const result = try unwrapErased(&r, try r.runProcSync(proc_value, args));
    try std.testing.expectEqual(.DISTINCT, result._type.type2.code);
}

test "a lambda with no captures inside a proc is a plain proc" {
    var r = Runner.init();
    defer r.deinit();

    // The inner lambda references nothing from f's scope, so the auto rule
    // compiles a plain proc; evaluating f yields that proc value.
    const proc_value = try r.compileSymbol(".f = \\(x: B32) AnyValue {(#anyValue \\() Unit {42})}\n", "f");

    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 7));
    const result = try unwrapErased(&r, try r.runProcSync(proc_value, args));
    try std.testing.expectEqual(.PROC, result._type.type2.code);
}

test "a closure that captures an assignment is callable" {
    var r = Runner.init();
    defer r.deinit();

    // x is bound by assignment; g captures it, so calling g adds the bound x.
    const f = try r.compileSymbol(".f = \\() B32 { x = (B32 5) g = \\(y: B32) B32 { (#add x y) } (g 9) }\n", "f");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(f, args);
    try expectValue(&r, result, u32, @as(u32, 14));
}

test "a proc returns its first parameter" {
    var r = Runner.init();
    defer r.deinit();

    // The body is just the first parameter, whose node is emitted before the
    // second parameter's binding: the result must still be the first. A bare
    // lambda takes In directly, so the input is the parameter product itself.
    const proc_value = try r.compileSymbol(".first = \\(a: B32, b: B32) B32 {a}\n", "first");

    const Inner = myc.Product(&.{ u32, u32 });
    const arg_val: Inner = .{ .data = .{ .@"0" = @as(u32, 0x11111111), .@"1" = @as(u32, 0x22222222) } };
    const args = try myc.AnyValue.init(Inner, r.io(), r.wo(), arg_val);

    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 0x11111111));
}

test "an assignment binds a value the body returns" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".f = \\() B8 { x = (B8 42) x }\n", "f");

    const args = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 0));
    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u8, @as(u8, 42));
}

test "an assignment binds a parameter for later statements" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".f = \\(a: B8) B8 { x = a x }\n", "f");

    const args = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 7));
    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u8, @as(u8, 7));
}

test "chained assignments thread values through the current scope" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".f = \\(a: B8) B8 { x = a y = x y }\n", "f");

    const args = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 9));
    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u8, @as(u8, 9));
}

test "add sums two B32 values with modular wrapping" {
    var r = Runner.init();
    defer r.deinit();

    // (add a b) lowers to an apply of the add32 accelerator Proc, which
    // performs unsigned modulo-2^32 addition. The compiler writes the adder's
    // program blob into the output store at compile time, so the package is
    // self-contained: a VM without the accelerator could interpret it.
    const proc_value = try r.compileSymbol(".plus = \\(a: B32, b: B32) B32 {(#add a b)}\n", "plus");

    // TODO(accelerators): spore-local copy; mvm.accelerators is not ported to
    // the new VM yet.
    const adder_prog = try full_adder.buildFullAdder(r.io(), r.wo());
    var adder_cids = [_]stores.CID{adder_prog.ref.cid};
    try std.testing.expect(try r.ro().exists(r.io(), &adder_cids));

    const Inner = myc.Product(&.{ u32, u32 });
    const cases = [_][2]u32{
        .{ 1, 2 },
        .{ 0xFFFF_FFFF, 1 },
        .{ 0xFFFF_FFFF, 0xFFFF_FFFF },
        .{ 0x8000_0000, 0x8000_0000 },
    };
    for (cases) |c| {
        const arg_val: Inner = .{ .data = .{ .@"0" = c[0], .@"1" = c[1] } };
        const args = try myc.AnyValue.init(Inner, r.io(), r.wo(), arg_val);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u32, c[0] +% c[1]);
    }
}

test "a proc calls a two-parameter proc lambda with an In-only input" {
    var r = Runner.init();
    defer r.deinit();

    // pick is a plain two-parameter proc; the call site passes the two
    // arguments as In directly, so pick reads them as fields 0 and 1 of its
    // input.
    const proc_value = try r.compileSymbol(".pick = \\(a: B32, b: B32) B64 {(#concat a b)}\n.f = \\(x: B32, y: B32) B64 {(pick x y)}\n", "f");

    const Inner = myc.Product(&.{ u32, u32 });
    const arg_val: Inner = .{ .data = .{ .@"0" = @as(u32, 0x11111111), .@"1" = @as(u32, 0x22222222) } };
    const args = try myc.AnyValue.init(Inner, r.io(), r.wo(), arg_val);

    const result = try r.runProc(proc_value, args);
    // concat(B32, B32) widens: Array[Bit, 64] holding both words,
    // element i at bit i (little-endian).
    try std.testing.expectEqual(myc.TypeCode.ARRAY, result._type.type2.code);
    var ht = try myc.ManagedType.init(r.io(), std.testing.allocator, r.ro(), result._type);
    defer ht.deinit();
    try std.testing.expect(ht.x == .array);
    try std.testing.expectEqual(@as(u32, 64), ht.x.array.len);
    const v = try myc.load(u64, r.io(), r.ro(), myc.Ref(u64){ .cid = result.ref.cid });
    try std.testing.expectEqual(@as(u64, 0x2222222211111111), v);
}

test "compiled select proc uses cond/condNot/unite to pick one of two B32s" {
    var r = Runner.init();
    defer r.deinit();

    const source =
        \\.select = \(which: B1, ifzero: B32, ifone: B32) B32 {(#unite (#cond which ifzero) (#condNot which ifone))}
        \\
    ;
    const proc_value = try r.compileSymbol(source, "select");

    const Inner = myc.Product(&.{ u1, u32, u32 });

    // which=1 -> pick ifzero.
    {
        const arg_val: Inner = .{ .data = .{ .@"0" = @as(u1, 1), .@"1" = @as(u32, 0x11111111), .@"2" = @as(u32, 0x22222222) } };
        const args = try myc.AnyValue.init(Inner, r.io(), r.wo(), arg_val);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u32, @as(u32, 0x11111111));
    }

    // which=0 -> pick ifone.
    {
        const arg_val: Inner = .{ .data = .{ .@"0" = @as(u1, 0), .@"1" = @as(u32, 0x11111111), .@"2" = @as(u32, 0x22222222) } };
        const args = try myc.AnyValue.init(Inner, r.io(), r.wo(), arg_val);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u32, @as(u32, 0x22222222));
    }
}

test "match lowers to cond/condNot/unite and selects an arm" {
    var r = Runner.init();
    defer r.deinit();

    // select(which, ifzero, ifone) uses match instead of raw cond primitives.
    const source =
        \\.select = \(which: B1, ifzero: B32, ifone: B32) B32 {(#match which { 0 => ifzero, 1 => ifone })}
        \\
    ;
    const proc_value = try r.compileSymbol(source, "select");

    const Inner = myc.Product(&.{ u1, u32, u32 });

    // which=1 -> ifone
    {
        const arg_val: Inner = .{ .data = .{ .@"0" = @as(u1, 1), .@"1" = @as(u32, 0x11111111), .@"2" = @as(u32, 0x22222222) } };
        const args = try myc.AnyValue.init(Inner, r.io(), r.wo(), arg_val);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u32, @as(u32, 0x22222222));
    }
    // which=0 -> ifzero
    {
        const arg_val: Inner = .{ .data = .{ .@"0" = @as(u1, 0), .@"1" = @as(u32, 0x11111111), .@"2" = @as(u32, 0x22222222) } };
        const args = try myc.AnyValue.init(Inner, r.io(), r.wo(), arg_val);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u32, @as(u32, 0x11111111));
    }
}

test "match with three arms selects in order" {
    var r = Runner.init();
    defer r.deinit();

    // tri(x) matches 0, 1, 2 against an 8-bit input.
    const source =
        \\.tri = \(x: B8) B8 {(#match x { 0 => 10, 1 => 20, 2 => 30 })}
        \\
    ;
    const proc_value = try r.compileSymbol(source, "tri");

    for ([_]u8{ 0, 1, 2 }) |x| {
        const args = try myc.AnyValue.init(u8, r.io(), r.wo(), x);
        const result = try r.runProc(proc_value, args);
        const want: u8 = switch (x) {
            0 => 10,
            1 => 20,
            else => 30,
        };
        try expectValue(&r, result, u8, want);
    }
}

test "match arms of differing widths erase to a common AnyValue" {
    var r = Runner.init();
    defer r.deinit();

    // The def returns AnyValue, so each match arm is a result position and is
    // erased into a real AnyValue cell. Differing concrete widths therefore
    // share the AnyValue type and the match compiles.
    const source =
        \\.f = \(x: B8) AnyValue {(#match x { 0 => (#anyValue 1), 1 => (#anyValue 256) })}
        \\
    ;
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    const pkg = try r.compilePackage(source, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    try std.testing.expectEqual(@as(usize, 1), pkg.ns.len);
}

test "match rejects a colon-pair case list" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B8) B8 {(#match x { 0: 10, 1: 20 })}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("match requires a `{key => value, ...}` case list", d.diags.items.items[0].msg);
}

test "match requires a LUT case list" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B8) B8 {(#match x {})}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("match requires a `{key => value, ...}` case list", d.diags.items.items[0].msg);
}

test "lookup table rejects a repeated key" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // An fnr body is dropped from the runtime namespace, so the duplicate is
    // the only diagnostic the compile reports.
    const output = try compileSource(&d.store, &d.diags, ".m = (#fnr () {\"a\" => 1, \"a\" => 2})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("lookup table repeats a case key", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "lookup table key equality normalizes number literals" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // 1 and 01 parse to the same key value.
    _ = try compileSource(&d.store, &d.diags, ".m = (#fnr () {1 => 2, 01 => 3})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("lookup table repeats a case key", d.diags.items.items[0].msg);
}

test "lookup table key equality is structural" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Structurally identical tuple keys collide...
    _ = try compileSource(&d.store, &d.diags, ".m = (#fnr () {{a, b} => 1, {a, b} => 2})\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("lookup table repeats a case key", d.diags.items.items[0].msg);
}

test "lookup table key equality distinguishes structures" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // ...but keys that differ in any leaf do not.
    const output = try compileSource(&d.store, &d.diags, ".m = (#fnr () {{a, b} => 1, {a, c} => 2})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
}

test "match case list rejects a repeated key" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B8) B8 {(#match x { 0 => 10, 0 => 20 })}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("lookup table repeats a case key", d.diags.items.items[0].msg);
}

test "a lookup table compiles to a proc with an inferred in and out" {
    var r = Runner.init();
    defer r.deinit();

    // With no expected type, a table's natural type is Proc[In, Out]: the
    // keys' and values' common natural types. Here In is Product[Bit, Bit]
    // (the tuple keys) and Out is Bit.
    const source =
        \\.and = {
        \\  {0, 0} => 0,
        \\  {1, 0} => 0,
        \\  {0, 1} => 0,
        \\  {1, 1} => 1,
        \\}
        \\
    ;
    const proc_value = try r.compileSymbol(source, "and");
    try std.testing.expectEqual(.PROC, proc_value._type.type2.code);

    var ht = try myc.ManagedType.init(r.io(), std.testing.allocator, r.ro(), proc_value._type);
    defer ht.deinit();
    const p = ht.x.proc;
    var in_ht = try myc.ManagedType.init(r.io(), std.testing.allocator, r.ro(), p.in);
    defer in_ht.deinit();
    try std.testing.expect(in_ht.x == .product);
    try std.testing.expectEqual(@as(usize, 2), in_ht.x.product.len);
    var out_ht = try myc.ManagedType.init(r.io(), std.testing.allocator, r.ro(), p.out);
    defer out_ht.deinit();
    try std.testing.expect(out_ht.x == .bit);

    const Inner = myc.Product(&.{ u1, u1 });
    const args = try myc.AnyValue.init(Inner, r.io(), r.wo(), Inner{ .data = .{ .@"0" = @as(u1, 1), .@"1" = @as(u1, 1) } });
    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, bool, true);
}

test "a lambda with a lookup table body matches its parameters" {
    var r = Runner.init();
    defer r.deinit();

    // The declared parameter list types the table's input and the return
    // annotation types its output; the tuple keys are matched against the
    // input product `{a, b}`.
    const source =
        \\.xor = \(a: #Bit, b: #Bit) #Bit {
        \\  {0, 0} => 0,
        \\  {1, 0} => 1,
        \\  {0, 1} => 1,
        \\  {1, 1} => 0,
        \\}
        \\
    ;
    const proc_value = try r.compileSymbol(source, "xor");

    const InputT = myc.Product(&.{ u1, u1 });
    // {1, 0} => 1
    {
        const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), InputT{ .data = .{ .@"0" = @as(u1, 1), .@"1" = @as(u1, 0) } });
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, bool, true);
    }
    // {1, 1} => 0
    {
        const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), InputT{ .data = .{ .@"0" = @as(u1, 1), .@"1" = @as(u1, 1) } });
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, bool, false);
    }
}

test "a lookup table catch-all matches the remaining input" {
    var r = Runner.init();
    defer r.deinit();

    // `_` is the default arm: any input that does not match an earlier key.
    const source = ".f = \\(x: B8) B8 { 0 => 10, _ => 20 }\n";
    const proc_value = try r.compileSymbol(source, "f");
    {
        const args = try myc.AnyValue.init(u8, r.io(), r.wo(), 0);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u8, 10);
    }
    {
        const args = try myc.AnyValue.init(u8, r.io(), r.wo(), 7);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u8, 20);
    }
}

test "a lookup table coerces to an expected proc type" {
    var r = Runner.init();
    defer r.deinit();

    // The type application sets the table's in/out to B8, widening the case
    // literals; passing the table where a Proc[B8, B8] parameter is expected
    // coerces it the same way. The coerced proc takes a B8 cell directly.
    const source =
        \\.f = ((#Proc B8 B8) { 0 => 10, 1 => 20 })
        \\.pick = \(p: (#Proc B8 B8)) (#Proc B8 B8) {p}
        \\.g = (pick { 0 => 10, 1 => 20 })
        \\
    ;
    {
        const proc_value = try r.compileSymbol(source, "f");
        const args = try myc.AnyValue.init(u8, r.io(), r.wo(), 1);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u8, 20);
    }
    {
        const proc_value = try r.compileSymbol(source, "g");
        const args = try myc.AnyValue.init(u8, r.io(), r.wo(), 0);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u8, 10);
    }
}

test "a #Bit proc type application coerces a lookup table" {
    var r = Runner.init();
    defer r.deinit();

    // The expected (#Proc #Bit #Bit) supplies both sides through the
    // ordinary type-expression and LUT-coercion paths; nothing here is
    // special-cased for Bit or Proc.
    const source = ".f = ((#Proc #Bit #Bit) { 0 => 1, 1 => 0 })\n";
    const proc_value = try r.compileSymbol(source, "f");
    {
        const args = try myc.AnyValue.init(bool, r.io(), r.wo(), true);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, bool, false);
    }
    {
        const args = try myc.AnyValue.init(bool, r.io(), r.wo(), false);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, bool, true);
    }
}

test "a #Bit proc call accepts literal arguments" {
    var r = Runner.init();
    defer r.deinit();

    // The literal 1 is emitted as the leaf Bit the #Bit parameter declares,
    // not as Array[Bit, 1]; the call's declared-input packing types it too.
    const source =
        \\.and = \(a: #Bit, b: #Bit) #Bit {
        \\    {0, 0} => 0,
        \\    {1, 0} => 0,
        \\    {0, 1} => 0,
        \\    {1, 1} => 1,
        \\}
        \\.f = \(a: #Bit, b: #Bit) #Bit {(and a 1)}
        \\
    ;
    const proc_value = try r.compileSymbol(source, "f");
    const P = myc.Product(&.{ u1, u1 });
    {
        const args = try myc.AnyValue.init(P, r.io(), r.wo(), P{ .data = .{ .@"0" = @as(u1, 0), .@"1" = @as(u1, 0) } });
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, bool, false);
    }
    {
        const args = try myc.AnyValue.init(P, r.io(), r.wo(), P{ .data = .{ .@"0" = @as(u1, 1), .@"1" = @as(u1, 0) } });
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, bool, true);
    }
}

test "a recursive #Bit match types its literal and self arms" {
    var r = Runner.init();
    defer r.deinit();

    // The arms mix Bit literals with a self-apply; every arm must analyze as
    // the leaf Bit or the match's UNITE rejects mismatched arms.
    const source =
        \\.lte = \(a: B32, b: B32, i: B32) Bit {
        \\    (#match (#eq i a) {
        \\        1 => 1,
        \\        0 => (#match (#eq i b) {
        \\            1 => 0,
        \\            0 => (#apply self ((#Product B32 B32 B32) {a, b, (#add i 1)})),
        \\        }),
        \\    })
        \\}
        \\.f = \(a: B32, b: B32) Bit {(lte a b 0)}
        \\
    ;
    const proc_value = try r.compileSymbol(source, "f");
    const P = myc.Product(&.{ u32, u32 });
    {
        const args = try myc.AnyValue.init(P, r.io(), r.wo(), P{ .data = .{ .@"0" = @as(u32, 3), .@"1" = @as(u32, 5) } });
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, bool, true);
    }
    {
        const args = try myc.AnyValue.init(P, r.io(), r.wo(), P{ .data = .{ .@"0" = @as(u32, 5), .@"1" = @as(u32, 3) } });
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, bool, false);
    }
}

test "match accepts a catch-all case" {
    var r = Runner.init();
    defer r.deinit();

    const source = ".f = \\(x: B8) B8 { (#match x { 0 => 10, _ => 20 }) }\n";
    const proc_value = try r.compileSymbol(source, "f");
    {
        const args = try myc.AnyValue.init(u8, r.io(), r.wo(), 0);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u8, 10);
    }
    {
        const args = try myc.AnyValue.init(u8, r.io(), r.wo(), 3);
        const result = try r.runProc(proc_value, args);
        try expectValue(&r, result, u8, 20);
    }
}

test "a lookup table must infer one exact type per side" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The values 1 and 256 have different natural widths, so there is no
    // common output type to infer; an explicit return type widens both.
    _ = try compileSource(&d.store, &d.diags, ".f = { 0 => 1, 1 => 256 }\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
}

test "a `_` catch-all must be the last case" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B8) B8 { _ => 1, 0 => 2 }\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a `_` catch-all must be the last case", d.diags.items.items[0].msg);
}

test "zip applies a proc pairwise over two arrays" {
    var r = Runner.init();
    defer r.deinit();

    // The table's inferred type is Proc[Product[Bit, Bit], Bit], matching
    // the element product of the two B32 arrays; the result is an
    // Array[Bit, 32] (a B32).
    const source =
        \\.and = {
        \\  {0, 0} => 0,
        \\  {1, 0} => 0,
        \\  {0, 1} => 0,
        \\  {1, 1} => 1,
        \\}
        \\.f = \(a: B32, b: B32) B32 { (#zip a b and) }
        \\
    ;
    const proc_value = try r.compileSymbol(source, "f");

    const InputT = myc.Product(&.{ u32, u32 });
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), InputT{ .data = .{ .@"0" = @as(u32, 0b1100), .@"1" = @as(u32, 0b1010) } });
    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 0b1000));
}

test "zip rejects arrays of different lengths" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(a: B8, b: B16) B8 { (#zip a b a) }\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("zip arrays must have the same length", d.diags.items.items[0].msg);
}

test "zip requires arrays" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B8) B8 { (#zip {1, 2} {3, 4} x) }\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("zip supports only known-size arrays", d.diags.items.items[0].msg);
}

test "macro expands in expression position" {
    var r = Runner.init();
    defer r.deinit();

    // `(Id v)` expands to `v`, so the argument 42 is substituted into the
    // lambda's body. The macro itself is dropped from the namespace.
    const source =
        \\.Id = (#fnr (v) v)
        \\.f = \() B8 {(Id 42)}
        \\
    ;
    const proc_value = try r.compileSymbol(source, "f");

    // A zero-parameter proc takes the empty product as its input.
    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);

    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u8, @as(u8, 42));
}

test "macro expansion nests so a macro can feed another" {
    var r = Runner.init();
    defer r.deinit();

    // Ibx (identity box) expands to its argument; the Inc macro's call then
    // expands around it, so an inner macro feeds an outer one.
    const source =
        \\.Ibx = (#fnr (x) x)
        \\.Inc = (#fnr (x) (#add x 1))
        \\.v = (Inc (Ibx (B32 41)))
        \\
    ;
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    const pkg = try r.compilePackage(source, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    // Both macros are dropped; only the value remains.
    try std.testing.expectEqual(@as(usize, 1), pkg.ns.len);
}

const TestHandler = struct {
    /// value is the request the last ask delivered.
    value: u8 = 0,
};

fn testAskFn(ctx: *anyopaque, x: u8) anyerror!u8 {
    const h: *TestHandler = @ptrCast(@alignCast(ctx));
    h.value = x;
    return x + 1;
}

test "compiled interact dispatches through the registered handler" {
    var r = Runner.init();
    defer r.deinit();

    // f(port) = interact(port, 7): the port is a (Port B8 B8), so the
    // request 7 and the response 8 are both B8. The registered handler
    // returns 8. A bare lambda takes In directly, so the input is the port
    // itself.
    const proc_value = try r.compileSymbol(".f = \\(port: (#Port B8 B8)) AnyValue {(#anyValue (#interact port (B8 7)))}\n", "f");

    const args = try myc.AnyValue.init(myc.Port(u8, u8), r.io(), r.wo(), myc.Port(u8, u8){ .token = 0x1234 });

    var handler = TestHandler{};
    const result = try r.runProcWith(proc_value, args, u8, u8, .{ .userdata = &handler, .ask = testAskFn });
    try std.testing.expectEqual(@as(u256, 0x1234), r.last_ask_token);
    try std.testing.expectEqual(@as(u8, 7), handler.value);
    try expectValue(&r, result, u8, @as(u8, 8));
}

test "unwrap derefs an AnyValue-wrapped port that interact dispatches" {
    var r = Runner.init();
    defer r.deinit();

    // f(p) = interact(unwrap((Port B8 B8), field(p, 0)), 7). The
    // build context marshals each of its ports as an AnyValue wrapping a
    // Port token (assembleCtx does AnyValue.init(Port, ...)), so
    // unwrap is the expression that recovers the raw 256-bit
    // token: it loads the AnyValue cell's ref, checked against the (Port
    // B8 B8) type (whose motor and sensor are B8, matching the request 7
    // and response 8). The product field keeps the AnyValue cell intact
    // (the apply input is dereffed by the VM, so a bare AnyValue param
    // would arrive as a Port).
    const proc_value = try r.compileSymbol(".f = \\(p: (#Product AnyValue)) AnyValue {(#anyValue (#interact (#unwrap (#Port B8 B8) (p 0)) (B8 7)))}\n", "f");

    const port_tok = myc.Port(u8, u8){ .token = 0xDEADBEEF };
    const PT = myc.Product(&.{myc.AnyValue});
    const av = try myc.AnyValue.init(myc.Port(u8, u8), r.io(), r.wo(), port_tok);
    const pv: PT = .{ .data = .{ .@"0" = av } };
    const args = try myc.AnyValue.init(PT, r.io(), r.wo(), pv);

    var handler = TestHandler{};
    const result = try r.runProcWith(proc_value, args, u8, u8, .{ .userdata = &handler, .ask = testAskFn });
    try std.testing.expectEqual(@as(u256, 0xDEADBEEF), r.last_ask_token);
    try std.testing.expectEqual(@as(u8, 7), handler.value);
    try expectValue(&r, result, u8, @as(u8, 8));
}

test "unwrap packs a deref'd port into a #Sum case payload" {
    var r = Runner.init();
    defer r.deinit();

    // g(p) = field((Sum (Port Unit Unit) B8){0: unwrap((Port Unit
    // Unit), field(p, 0))}, 0). A linux.Input/Output case payload is exactly
    // a (Port Unit Unit), so proving the deref'd port rounds-trips through a
    // Sum literal shows the stdinAttach/stdoutPort/stderrPort helpers build
    // their sums correctly. The result is dynamic (field's result type is not
    // tracked), so the def returns AnyValue and the test checks the resulting
    // Port value directly.
    const proc_value = try r.compileSymbol(".g = \\(p: (#Product AnyValue)) AnyValue {(#anyValue (((#Sum (#Port Unit Unit) B8) {0 : (#unwrap (#Port Unit Unit) (p 0))}) 0))}\n", "g");

    const port_tok = myc.Port(void, void){ .token = 0xCAFEBABE };
    const PT = myc.Product(&.{myc.AnyValue});
    const av = try myc.AnyValue.init(myc.Port(void, void), r.io(), r.wo(), port_tok);
    const pv: PT = .{ .data = .{ .@"0" = av } };
    const args = try myc.AnyValue.init(PT, r.io(), r.wo(), pv);

    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, myc.Port(void, void), port_tok);
}

test "string literal compiles to a String value" {
    var r = Runner.init();
    defer r.deinit();

    // compileSymbol requires a clean compile (zero diagnostics), so reaching
    // here proves a string literal in a lambda body compiles.
    const proc_value = try r.compileSymbol(".f = \\() String {\"hello\"}\n", "f");

    // A zero-parameter proc takes the empty product as its input.
    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);
    const want = try myc.String.init(r.io(), r.wo(), "hello");
    try expectValue(&r, result, myc.String, want);
}

test "double-quoted string literal decodes its escapes" {
    var r = Runner.init();
    defer r.deinit();

    // The source literal is "a\nb\t\\\"\x41": newline, tab, a backslash, a
    // quote, and `A` all come from escape sequences.
    const proc_value = try r.compileSymbol(".f = \\() String {\"a\\nb\\t\\\\\\\"\\x41\"}\n", "f");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);
    const want = try myc.String.init(r.io(), r.wo(), "a\nb\t\\\"A");
    try expectValue(&r, result, myc.String, want);
}

test "backtick string literal is taken verbatim" {
    var r = Runner.init();
    defer r.deinit();

    // The source literal is `a\nb`: the backslash and `n` are two bytes of
    // the value, not a newline.
    const proc_value = try r.compileSymbol(".f = \\() String {`a\\nb`}\n", "f");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);
    const want = try myc.String.init(r.io(), r.wo(), "a\\nb");
    try expectValue(&r, result, myc.String, want);
}

test "SmallString decodes a double-quoted literal's escapes" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const v = try evalScript(&d.store, &d.diags, myccanon.MycSmallString, ".SS = (#Product (#Array Byte 31) (#Array Bit 5) (#Array Bit 3))\n(SS \"a\\x62c\")\n");
    const bytes = std.mem.asBytes(&v);
    try std.testing.expectEqualStrings("abc", bytes[0..3]);
    try std.testing.expectEqual(@as(u8, 3), bytes[31]);
}

test "concat of two Strings builds one flat String" {
    var r = Runner.init();
    defer r.deinit();

    // A concat of two (List Byte) operands lowers to a real list concat — a
    // flat String — rather than a nested Product, so path/ref strings built at
    // runtime concatenate into a single String.
    const proc_value = try r.compileSymbol(".f = \\() String {(#concat \"ab\" \"cd\")}\n", "f");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);
    const want = try myc.String.init(r.io(), r.wo(), "abcd");
    try expectValue(&r, result, myc.String, want);
}

test "concat with an empty list does not shift the elements" {
    var r = Runner.init();
    defer r.deinit();

    // The empty list's data blob is zero bytes; concatenating it must not
    // offset the following elements (a padded empty blob used to shift them).
    const proc_value = try r.compileSymbol(".f = \\() (#List B32) {(#concat ((#List B32) []) ((#List B32) [1, 2]))}\n", "f");

    const InputT = myc.Product(&.{});
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), InputT{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    const want_items = [_]u32{ 1, 2 };
    const want = try myc.List(u32).init(r.io(), r.wo(), want_items[0..]);
    try expectValue(&r, result, myc.List(u32), want);
}

test "concat of lists whose elements carry refs syncs without a changed CID" {
    var r = Runner.init();
    defer r.deinit();

    // Concatenating two List[String] values must key the concatenated data
    // blob by the element type's Run descriptor. LIST_CONCAT used to fall back
    // to an Opaque element type for the key, so syncing the result as
    // List[String] recomputed a different CID (CIDChanged).
    const proc_value = try r.compileSymbol(".f = \\() (#List String) {(#concat ((#List String) [\"ab\"]) ((#List String) [\"cd\"]))}\n", "f");

    const InputT = myc.Product(&.{});
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), InputT{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);
    const want_items = [_]myc.String{
        try myc.String.init(r.io(), r.wo(), "ab"),
        try myc.String.init(r.io(), r.wo(), "cd"),
    };
    const want = try myc.List(myc.String).initPacked(r.io(), std.testing.allocator, r.wo(), want_items[0..]);
    try expectValue(&r, result, myc.List(myc.String), want);
}

test "type application builds a product value from field literals" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".f = \\() (#Product String String) {((#Product String String) {\"hi\", \"yo\"})}\n", "f");

    // A zero-parameter proc takes the empty product as its input.
    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    const P = myc.Product(&.{ myc.String, myc.String });
    const want_val: P = .{ .data = .{
        .@"0" = try myc.String.init(r.io(), r.wo(), "hi"),
        .@"1" = try myc.String.init(r.io(), r.wo(), "yo"),
    } };
    try expectValue(&r, result, P, want_val);
}

test "a recursive countdown from 3 to 0 terminates" {
    var r = Runner.init();
    defer r.deinit();

    // countdown decrements its argument by recursing: each `(apply self n-1)`
    // applies the currently-running proc (the `self` op) to the smaller input.
    // At 0 the base arm returns without recursing, so the countdown from 3 to
    // 0 stops and returns 0.
    const proc_value = try r.compileSymbol(
        \\.countdown = \(n: B8) B8 {
        \\    (#match n {
        \\        0 => 250,
        \\        1 => (#apply self (B8 0)),
        \\        2 => (#apply self (B8 1)),
        \\        3 => (#apply self (B8 2)),
        \\    })
        \\}
        \\
    , "countdown");

    // A single-parameter proc takes In directly (its input is the byte itself).
    for ([_]u8{ 0, 1, 2, 3 }) |n| {
        const args = try myc.AnyValue.init(u8, r.io(), r.wo(), n);
        const result = try r.runProcSync(proc_value, args);
        try expectValue(&r, result, u8, @as(u8, 250));
    }
}

test "type application builds a tagged union value from a single-case literal" {
    var r = Runner.init();
    defer r.deinit();

    // Construct {hi: 300} of (TaggedUnion {lo: B8, hi: B16}): payload 16 bits,
    // 1 tag bit set to 1 => a 17-bit value whose payload is 300.
    const proc_value = try r.compileSymbol(".f = \\() (#TaggedUnion {.lo = B8 .hi = B16}) {((#TaggedUnion {.lo = B8 .hi = B16}) {.hi = 300})}\n", "f");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    // The result is a Distinct carrying the union (Sum) base and the SumInfo
    // mark; it must decode to payload 300 with tag 1.
    try std.testing.expectEqual(.DISTINCT, result._type.type2.code);
    const dbits = comptime @bitSizeOf(myc.DistinctType);
    var dbytes: [(dbits / 8)]u8 = undefined;
    _ = try r.ro().get(r.io(), result._type.ref.cid, &dbytes);
    var d: myc.DistinctType = undefined;
    @memcpy(std.mem.asBytes(&d)[0 .. dbits / 8], &dbytes);

    var ht = try myc.ManagedType.init(r.io(), std.testing.allocator, r.ro(), d.base);
    defer ht.deinit();
    try std.testing.expectEqual(@as(usize, 2), ht.x.sum.len);

    const total_bits = try ht.x.sizeOf(r.io(), std.testing.allocator, r.ro());
    try std.testing.expectEqual(@as(usize, 17), total_bits);

    var buf: [8]u8 = undefined;
    const got = try r.ro().get(r.io(), result.ref.cid, &buf);
    try std.testing.expectEqual(@as(usize, (17 + 7) / 8), got);

    // Low 16 bits hold the payload (little-endian); bit 16 is the tag.
    var payload: u16 = 0;
    for (0..2) |k| payload |= @as(u16, buf[k]) << @intCast(8 * k);
    try std.testing.expectEqual(@as(u16, 300), payload);
    try std.testing.expectEqual(@as(u8, 1), (buf[2] >> 0) & 1);
}

test "a value is crafted into a unit product" {
    var r = Runner.init();
    defer r.deinit();

    // A B8 value checked against a one-field Product[B8] type is crafted
    // into the product.
    const proc_value = try r.compileSymbol(".B8 = (#Array #Bit 8)\n.f = \\(x: B8) AnyValue {(#anyValue ((#Product B8) {x,}))}\n", "f");

    const args = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 7));
    const result = try r.runProcSync(proc_value, args);

    const P = myc.Product(&.{u8});
    const want_val: P = .{ .data = .{ .@"0" = @as(u8, 7) } };
    try expectValue(&r, result, P, want_val);
}

test "a value is crafted into a unit array" {
    var r = Runner.init();
    defer r.deinit();

    // A B8 value checked against an Array[B8, 1] type is crafted into the
    // single-cell array.
    const proc_value = try r.compileSymbol(".B8 = (#Array #Bit 8)\n.g = \\(x: B8) AnyValue {(#anyValue ((#Array B8 1) x))}\n", "g");

    const args = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 7));
    const result = try r.runProcSync(proc_value, args);

    const A = myc.Array(myc.Array(myc.Bit, 8), 1);
    const want_val: A = .{ .slots = 0b00000111 };
    try expectValue(&r, result, A, want_val);
}

test "an array literal of bits crafts into #Array[#Bit, 8]" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".h = \\() AnyValue {(#anyValue ((#Array #Bit 8) [1, 0, 1, 0, 1, 0, 1, 0]))}\n", "h");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    try expectValue(&r, result, u8, @as(u8, 0b01010101));
}

test "list literal primitive builds a #List" {
    var r = Runner.init();
    defer r.deinit();

    // (#list [...] ) builds a mycelium List; the element type comes from the
    // literal itself (here, a list of Strings).
    const proc_value = try r.compileSymbol(".m = \\() AnyValue {(#anyValue (#list [\"ab\", \"cd\"]))}\n", "m");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    const items = [_]myc.String{
        try myc.String.init(r.io(), r.wo(), "ab"),
        try myc.String.init(r.io(), r.wo(), "cd"),
    };
    const list = try myc.List(myc.String).initPacked(r.io(), std.testing.allocator, r.wo(), items[0..]);
    try expectValue(&r, result, myc.List(myc.String), list);
}

test "an array literal with a #List expected type compiles into a #List" {
    var r = Runner.init();
    defer r.deinit();

    // An [a, b, c] literal compiles into a List(T) when the inferred/expected
    // type is (List T): here (List Byte).
    const proc_value = try r.compileSymbol(".n = \\() AnyValue {(#anyValue ((#List Byte) [1, 2, 3]))}\n", "n");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    const items = [_]u8{ 1, 2, 3 };
    const list = try myc.List(u8).init(r.io(), r.wo(), items[0..]);
    try expectValue(&r, result, myc.List(u8), list);
}

test "call syntax accesses an array slot" {
    var r = Runner.init();
    defer r.deinit();

    // (xs i) accesses the i-th element of an Array[Bit, 8] parameter.
    const proc_value = try r.compileSymbol(".f = \\(xs: (#Array #Bit 8), i: B32) AnyValue {(#anyValue (xs i))}\n", "f");

    const InputT = myc.Product(&.{ u8, u32 });
    const arg_val: InputT = .{ .data = .{ .@"0" = @as(u8, 0b1010), .@"1" = @as(u32, 1) } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    // The slot holds a Bit: a lone bit, which is a bool on the Zig side.
    try expectValue(&r, result, bool, true);
}

test "call syntax assigns an array slot" {
    var r = Runner.init();
    defer r.deinit();

    // (xs 2 1) evaluates to a copy of xs with bit 2 set.
    const proc_value = try r.compileSymbol(".g = \\(xs: (#Array #Bit 8)) AnyValue {(#anyValue (xs 2 1))}\n", "g");

    const args = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 0b000));
    const result = try r.runProcSync(proc_value, args);

    try expectValue(&r, result, u8, @as(u8, 0b100));
}

test "array call assignment with a dynamic index" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".h = \\(xs: (#Array #Bit 8), i: B32, v: B1) AnyValue {(#anyValue (xs i v))}\n", "h");

    const InputT = myc.Product(&.{ u8, u32, u1 });
    const arg_val: InputT = .{ .data = .{ .@"0" = @as(u8, 0b10000000), .@"1" = @as(u32, 3), .@"2" = 1 } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    try expectValue(&r, result, u8, @as(u8, 0b10001000));
}

test "list call syntax accesses an element" {
    var r = Runner.init();
    defer r.deinit();

    // (l i) accesses the i-th Byte of a List[Byte].
    const proc_value = try r.compileSymbol(".k = \\(l: (#List Byte), i: B32) AnyValue {(#anyValue (l i))}\n", "k");

    const items = [_]u8{ 10, 20, 30 };
    const list = try myc.List(u8).init(r.io(), r.wo(), items[0..]);
    const InputT = myc.Product(&.{ myc.List(u8), u32 });
    const arg_val: InputT = .{ .data = .{ .@"0" = list, .@"1" = @as(u32, 1) } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    try expectValue(&r, result, u8, @as(u8, 20));
}

test "call syntax accesses product fields by index" {
    var r = Runner.init();
    defer r.deinit();

    // (p idx) reads the idx-th field of a Product.
    const proc_value = try r.compileSymbol(".f = \\(p: (#Product B8 B32)) AnyValue {(#anyValue (p 1))}\n", "f");

    const InputT = myc.Product(&.{ u8, u32 });
    const arg_val: InputT = .{ .data = .{ .@"0" = @as(u8, 3), .@"1" = @as(u32, 42) } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    try expectValue(&r, result, u32, 42);
}

test "call syntax accesses a sum case and returns WHICH" {
    var r = Runner.init();
    defer r.deinit();

    // (x idx) reads the idx-th case of a Sum (the mvm faults if the case is
    // not active); (x) is WHICH — the active case index as a B32.
    const src = ".S = (#Sum B1 B8)\n" ++
        ".f = \\(x: S) AnyValue {(#anyValue (x 1))}\n" ++
        ".g = \\(x: S) AnyValue {(#anyValue (x))}\n";
    const proc_value = try r.compileSymbol(src, "f");
    const which_value = try r.compileSymbol(src, "g");

    const SumT = myc.Sum(&.{ u1, u8 });
    const sum_val: SumT = .{ .tag = 1, .data = 7 };
    const args = try myc.AnyValue.init(SumT, r.io(), r.wo(), sum_val);
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u8, 7);

    const which = try r.runProcSync(which_value, args);
    try expectValue(&r, which, u32, 1);
}

test "dot syntax accesses struct fields by name" {
    var r = Runner.init();
    defer r.deinit();

    // x.b reads field b of a Struct.
    const proc_value = try r.compileSymbol(".S = (#Struct {.a = B8 .b = B32})\n.f = \\(x: S) AnyValue {(#anyValue x.b)}\n", "f");

    const InputT = myc.Product(&.{ u8, u32 });
    const arg_val: InputT = .{ .data = .{ .@"0" = @as(u8, 3), .@"1" = @as(u32, 42) } };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    try expectValue(&r, result, u32, 42);
}

test "an assignment-bound struct is accessed by field name" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".f = \\() AnyValue { s = ((#Struct {.a = B8 .b = B32}) {.a = 1 .b = 42}) (#anyValue s.b) }\n", "f");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    try expectValue(&r, result, u32, 42);
}

test "an assignment-bound tagged union is accessed by case name and WHICH" {
    var r = Runner.init();
    defer r.deinit();

    const src = ".U = (#TaggedUnion {.n = B8 .u = Unit})\n" ++
        ".f = \\() AnyValue { t = (U {.n = 42}) (#anyValue t.n) }\n" ++
        ".g = \\() AnyValue { t = (U {.n = 42}) (#anyValue (t)) }\n";
    const proc_value = try r.compileSymbol(src, "f");
    const which_value = try r.compileSymbol(src, "g");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u8, 42);

    const which = try r.runProcSync(which_value, args);
    try expectValue(&r, which, u32, 0);
}

test "dot syntax chains nested struct fields" {
    var r = Runner.init();
    defer r.deinit();

    const src = ".Inner = (#Struct {.v = B32})\n" ++
        ".Outer = (#Struct {.inner = Inner})\n" ++
        ".f = \\(x: Outer) AnyValue { (#anyValue x.inner.v) }\n";
    const proc_value = try r.compileSymbol(src, "f");

    const InnerT = myc.Product(&.{u32});
    const OuterT = myc.Product(&.{InnerT});
    const arg_val: OuterT = .{ .data = .{ .@"0" = InnerT{ .data = .{ .@"0" = @as(u32, 42) } } } };
    const args = try myc.AnyValue.init(OuterT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u32, 42);
}

test "a top-level numeric typed constant compiles" {
    var r = Runner.init();
    defer r.deinit();

    const src = ".n = (B8 1)\n.f = \\() AnyValue { (#anyValue n) }\n";
    const proc_value = try r.compileSymbol(src, "f");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u8, 1);
}

test "a top-level struct typed constant compiles" {
    var r = Runner.init();
    defer r.deinit();

    // The constant's body is a Struct literal, so it evaluates at compile
    // time: the fields are folded into a Struct value in the package namespace.
    const src = ".Platform = (#Struct {.arch = String .n = B32})\n" ++
        ".X86 = (Platform {.arch = \"x86_64\" .n = 7})\n" ++
        ".f = \\() AnyValue { (#anyValue X86.n) }\n";
    const proc_value = try r.compileSymbol(src, "f");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u32, 7);
}

test "a top-level tagged-union typed constant compiles" {
    var r = Runner.init();
    defer r.deinit();

    // The same compile-time evaluation lowers a TaggedUnion literal: the
    // active case is selected by the body's export.
    const src = ".Shape = (#TaggedUnion {.circle = B16 .square = B32})\n" ++
        ".X = (Shape {.square = 9})\n" ++
        ".f = \\() B32 { X.square }\n";
    const proc_value = try r.compileSymbol(src, "f");

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u32, 9);
}

const ns_source =
    \\.Entry = (#Product String AnyValue)
    \\.NS = (#List Entry)
    \\
    \\/// getIdx scans the namespace from index i forward for a name match. When i
    \\/// has reached the namespace's length, the entry is past the end and Nothing
    \\/// is returned. Otherwise the entry at i is checked: a match yields Just, and
    \\/// a miss recurses on i+1.
    \\.getIdx = \(ns: NS, i: B32, name: String) (Maybe AnyValue) {
    \\    len = (#listlen ns)
    \\    (#match (#eq i len) {
    \\        0 => (#match (#eq name ((#listslot ns i) 0)) {
    \\                0 => (#apply self ((#Product NS B32 String) {ns, (#add i 1), name})),
    \\                1 => {.just = ((#listslot ns i) 1)},
    \\            }),
    \\        1 => {.nothing = {}},
    \\    })
    \\}
    \\
    \\/// get returns the value stored at name in the namespace, or Nothing when no
    \\/// entry matches.
    \\.get = \(ns: NS, name: String) (Maybe AnyValue) {
    \\    (getIdx ns 0 name)
    \\}
;
const ns_EntryT = myc.Product(&.{ myc.String, myc.AnyValue });
const ns_NST = myc.List(ns_EntryT);

const cg = @import("codegen.zig");
const scope_mod = @import("scope.zig");

/// nsMaybeType builds the compiled preamble's `Maybe AnyValue` descriptor:
/// the TaggedUnion {nothing: Unit, just: AnyValue} Distinct, through the
/// compiler's own buildUnionType path.
fn nsMaybeType(r: *Runner) !myc.AnyType {
    const unit_at = (try myc.AnyValue.init(myc.Unit, r.io(), r.wo(), myc.Unit{ .data = .{} }))._type;
    const empty: myc.AnyValue = .{ ._type = .{ .type2 = myc.Type2.Opaque, .ref = .{ .cid = 0 } }, .ref = .{ .cid = 0 } };
    const av_at = (try myc.AnyValue.init(myc.AnyValue, r.io(), r.wo(), empty))._type;
    var unit_dt: myc.DynType = undefined;
    var av_dt: myc.DynType = undefined;
    {
        var ht = try myc.ManagedType.init(r.io(), std.testing.allocator, r.ro(), unit_at);
        defer ht.deinit();
        unit_dt = ht.x;
    }
    {
        var ht = try myc.ManagedType.init(r.io(), std.testing.allocator, r.ro(), av_at);
        defer ht.deinit();
        av_dt = ht.x;
    }
    const fields = [_]scope_mod.StructLayoutField{
        .{ .name = "nothing", .ty = unit_dt },
        .{ .name = "just", .ty = av_dt },
    };
    return (try cg.buildUnionType(std.testing.allocator, r.io(), r.wo(), .{ .fields = &fields })).at;
}

/// nsMaybeWant rebuilds the compiled Maybe value+descriptor pair for an
/// expectation: the base Sum (nothing = case 0, just = case 1) bytes under
/// the Distinct descriptor, keyed by the Distinct's own type cid
/// (values.storeKey) — the salt the erased cell's readers derive.
fn nsMaybeWant(r: *Runner, comptime P: type, comptime active: usize, payload: P) !myc.AnyValue {
    const Base = myc.Sum(&.{ myc.Unit, myc.AnyValue });
    const sk = (try nsMaybeType(r)).ref.cid;
    const nbytes = (@bitSizeOf(Base) + 7) / 8;
    var buf: [nbytes]u8 = @splat(0);
    const src = std.mem.asBytes(&Base.init(P, active, payload));
    @memcpy(buf[0..@min(src.len, nbytes)], src[0..@min(src.len, nbytes)]);
    // Mask the trailing padding bits (beyond the Sum's bit size) that the
    // struct's memory representation carries but the VM's bit-packed bytes
    // do not.
    const rem = @bitSizeOf(Base) % 8;
    if (rem != 0) buf[nbytes - 1] &= @as(u8, (1 << @intCast(rem)) - 1);
    const cid = try r.wo().post(r.io(), sk, buf[0..nbytes]);
    return .{ ._type = try nsMaybeType(r), .ref = .{ .cid = cid } };
}

/// expectMaybe asserts a Maybe AnyValue result against an active case.
fn expectMaybe(r: *Runner, result: myc.AnyValue, comptime P: type, comptime active: usize, payload: P) !void {
    const want = try nsMaybeWant(r, P, active, payload);
    try std.testing.expectEqual(want._type.ref.cid, result._type.ref.cid);
    try std.testing.expectEqual(want.ref.cid, result.ref.cid);
}

/// nsEntry builds a namespace entry naming `name` with the AnyValue of `v`.
fn nsEntry(r: *Runner, name: []const u8, v: u32) !ns_EntryT {
    const s = try myc.String.init(r.io(), r.wo(), name);
    const av = try myc.AnyValue.init(u32, r.io(), r.wo(), v);
    return .{ .data = .{ .@"0" = s, .@"1" = av } };
}

/// nsGet runs the compiled `get` proc against a namespace list.
fn nsGet(r: *Runner, proc_value: myc.AnyValue, entries: []const ns_EntryT, name: []const u8) !myc.AnyValue {
    const ns = try myc.List(ns_EntryT).initPacked(r.io(), std.testing.allocator, r.wo(), entries);
    const In = myc.Product(&.{ ns_NST, myc.String });
    const in_val: In = .{ .data = .{ .@"0" = ns, .@"1" = try myc.String.init(r.io(), r.wo(), name) } };
    const args = try myc.AnyValue.init(In, r.io(), r.wo(), in_val);
    return r.runProcSync(proc_value, args);
}

test "ns.get returns the stored value as Just and misses as Nothing" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(ns_source, "get");

    const entries = [_]ns_EntryT{
        try nsEntry(&r, "stdin", 1),
        try nsEntry(&r, "stdout", 2),
        try nsEntry(&r, "stderr", 3),
        try nsEntry(&r, "sys", 4),
    };

    // Found near the end of the list.
    {
        const result = try nsGet(&r, proc_value, &entries, "stderr");
        try expectMaybe(&r, result, myc.AnyValue, 1, try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 3)));
    }
    // Found at the base entry (index 0).
    {
        const result = try nsGet(&r, proc_value, &entries, "stdin");
        try expectMaybe(&r, result, myc.AnyValue, 1, try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 1)));
    }
    // Missing name: Nothing.
    {
        const result = try nsGet(&r, proc_value, &entries, "nope");
        try expectMaybe(&r, result, myc.Unit, 0, myc.Unit{ .data = .{} });
    }
}

test "ns.get on an empty namespace returns Nothing" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(ns_source, "get");

    const result = try nsGet(&r, proc_value, &.{}, "any");
    try expectMaybe(&r, result, myc.Unit, 0, myc.Unit{ .data = .{} });
}

test "cross-package String into an AnyValue parameter erases without BitLengthMismatch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    // Package "a" exports a proc with an AnyValue param (mirroring build.spawn);
    // package "b" imports it and passes a concrete String through the AnyValue
    // slot. The descriptor-driven call site erases the String into a real
    // AnyValue cell, so the apply must not BitLengthMismatch.
    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(std.testing.io, "a/a.sp", 0o100644, ".process = \\(ctx: String, op: String, input: AnyValue) String { op }\n");
    try w.putFile(std.testing.io, "b/b.sp", 0o100644, "a = (#import \"a\")\n" ++
        ".go = \\() String {(a.process \"ctx\" \"op.name\" (#anyValue \"hello\"))}\n");
    const root = try (try w.flush(std.testing.io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();
    const pkg = try session.build(std.testing.io, "b", &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    const go_value = blk: {
        const entries = try zmyc.unmarshal([]myccanon.NSEntry, allocator, std.testing.io, store.ro(), pkg.ns);
        defer allocator.free(entries);
        for (entries) |e| {
            const key = try zmyc.unmarshal([]u8, allocator, std.testing.io, store.ro(), e.key);
            defer allocator.free(key);
            if (std.mem.eql(u8, key, "go")) break :blk e.value;
        }
        return error.SymbolNotFound;
    };

    const InputT = myc.Product(&.{});
    const arg_val: InputT = .{ .data = .{} };
    const args = try myc.AnyValue.init(InputT, std.testing.io, store.wo(), arg_val);
    // go is a Proc[Unit, String]; wrap it so it can be applied through the
    // AnyValue interface and return a boxed cell.
    const wrapper = codegen_mod.wrapAnyValue(store.ro(), std.testing.io, store.wo(), allocator, go_value, args._type) catch |err| switch (err) {
        error.NotImplemented => return error.SkipZigTest,
        else => |e| return e,
    };
    const proc = myc.Proc(myc.AnyValue, myc.AnyValue){ .prog = wrapper };
    const result = mvm.doApply(myc.AnyValue, myc.AnyValue, std.testing.io, allocator, store.ro(), store.wo(), proc, args) catch |err| switch (err) {
        error.NotImplemented => return error.SkipZigTest,
        else => |e| return e,
    };

    const want_str = try myc.String.init(std.testing.io, store.wo(), "op.name");
    const want = try myc.AnyValue.init(myc.String, std.testing.io, store.wo(), want_str);
    try std.testing.expectEqual(want._type.type2.code, result._type.type2.code);
    try std.testing.expectEqual(want.ref.cid, result.ref.cid);
}

test "cross-file references within a package resolve" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();

    // Each case is a two-file package where the second file references a
    // symbol defined in the first (or, for the forward cases, the first
    // references a value or type defined in the second). All must compile
    // cleanly.
    const cases = [_][2]spore.File{
        // A value reference across files.
        .{ .{ .name = "a.sp", .contents = ".x = 42\n" }, .{ .name = "b.sp", .contents = ".y = x\n" } },
        // A forward value reference across files.
        .{ .{ .name = "a.sp", .contents = ".y = x\n" }, .{ .name = "b.sp", .contents = ".x = 42\n" } },
        // A function call and a type reference across files.
        .{ .{ .name = "a.sp", .contents = ".T = (#Product B8 B8)\n.f = \\(x: B8) B8 {x}\n" }, .{ .name = "b.sp", .contents = ".g = \\(x: B8) B8 {(f x)}\n.u = T\n" } },
        // A forward type reference: the first file uses a type defined later.
        .{ .{ .name = "a.sp", .contents = ".f = \\(x: T) T {x}\n" }, .{ .name = "b.sp", .contents = ".T = (#Product B8 B8)\n" } },
    };

    for (cases) |case| {
        const files = [_]spore.File{ case[0], case[1] };
        const output = try compileFiles(&store, &diags, files[0..]);
        _ = output;
        if (diags.count() > 0) {
            const rendered = try diags.render(allocator);
            defer allocator.free(rendered);
            std.debug.print("DIAGS:\n{s}\n", .{rendered});
        }
        try std.testing.expectEqual(@as(usize, 0), diags.count());
    }
}

test "a named type resolves in its declaring file's scope" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();

    // Package "leaf" exports a struct type. Only a.sp imports it, so when
    // b.sp resolves Q — declared in a.sp as a struct whose field is
    // leaf.T — the field's type must resolve in a.sp's scope, not b.sp's.
    const mod_leaf = try compileSource(&d.store, &d.diags, ".T = (#Struct {.n = B8})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());

    var imports = compiler_mod.ImportMap.init(std.testing.allocator);
    defer imports.deinit();
    try imports.put("leaf", mod_leaf);

    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, imports, testMvm());
    defer compiler.deinit();
    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "leaf = (#import \"leaf\")\n.Q = (#Struct {.t = leaf.T})\n" },
        .{ .name = "b.sp", .contents = ".f = \\(q: Q) B8 {q.t.n}\n" },
    };
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    _ = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], .{}, &diags);

    if (diags.count() > 0) {
        const rendered = try diags.render(std.testing.allocator);
        defer std.testing.allocator.free(rendered);
        std.debug.print("DIAGS:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), diags.count());
}

test "a type member access resolves through an import" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();

    // Package "leaf" exports an enum; a.sp imports it and names a variant
    // through the imported type.
    const mod_leaf = try compileSource(&d.store, &d.diags, ".E = (#Enum 2 {RED, GREEN, BLUE})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());

    var imports = compiler_mod.ImportMap.init(std.testing.allocator);
    defer imports.deinit();
    try imports.put("leaf", mod_leaf);

    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, imports, testMvm());
    defer compiler.deinit();
    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "leaf = (#import \"leaf\")\n.f = \\() leaf.E {leaf.E.GREEN}\n" },
    };
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    _ = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], .{}, &diags);

    if (diags.count() > 0) {
        const rendered = try diags.render(std.testing.allocator);
        defer std.testing.allocator.free(rendered);
        std.debug.print("DIAGS:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), diags.count());
}

test "a def may reference a def declared later" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();

    // The constant chain is declared in reverse dependency order: stable
    // reads v, v reads the type V, and f reads stable.
    const source =
        \\.V = (#Struct {.n = B8})
        \\.f = \() B8 { stable.n }
        \\.stable = v
        \\.v = (V {.n = 7})
        \\
    ;
    const files = [_]spore.File{.{ .name = "a.sp", .contents = source }};
    const output = try compileFiles(&store, &diags, files[0..]);
    _ = output;
    if (diags.count() > 0) {
        const rendered = try diags.render(allocator);
        defer allocator.free(rendered);
        std.debug.print("DIAGS:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    // The lowered values are real: f returns v's field through the alias.
    var r = Runner.init();
    defer r.deinit();
    const f = try r.compileSymbol(source, "f");
    const InputT = myc.Product(&.{});
    const args = try myc.AnyValue.init(InputT, r.io(), r.wo(), InputT{ .data = .{} });
    const result = try r.runProcSync(f, args);
    try expectValue(&r, result, u8, 7);
}

test "a def dependency cycle is diagnosed, not looped" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();

    const files = [_]spore.File{.{ .name = "a.sp", .contents = ".a = b\n.b = a\n" }};
    _ = try compileFiles(&store, &diags, files[0..]);

    // A cycle falls back to declaration order, so the forward reference is
    // reported as an undefined symbol (and compilation terminates instead of
    // recursing forever).
    try std.testing.expect(diags.count() > 0);

    // A cyclic *type* alias is bounded the same way.
    const alias_files = [_]spore.File{.{ .name = "t.sp", .contents = ".T = U\n.U = T\n.f = \\(x: T) Unit {}\n" }};
    _ = try compileFiles(&store, &diags, alias_files[0..]);
    try std.testing.expect(diags.count() > 0);
}

test "deeply nested structural types resolve" {
    var r = Runner.init();
    defer r.deinit();

    // The alias bound counts alias follows, not structural nesting: a Struct
    // nested far deeper than max_type_alias_depth must still resolve. If it
    // did not, T would fall back to a flat literal encoding instead of a
    // type alias (an AnyType-carrying value).
    var src: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer src.deinit();
    try src.writer.writeAll(".T = ");
    var i: usize = 0;
    while (i < 64) : (i += 1) try src.writer.writeAll("(#Struct {.v = ");
    try src.writer.writeAll("B8");
    i = 0;
    while (i < 64) : (i += 1) try src.writer.writeAll("})");
    try src.writer.writeAll("\n");
    const text = try src.toOwnedSlice();
    defer std.testing.allocator.free(text);

    const t = try r.compileSymbol(text, "T");
    try std.testing.expectEqual(myc.Type2.AnyType, t._type.type2);
}

test "a function call with a B8 return type compiles" {
    const allocator = std.testing.allocator;
    var store = stores.Mem.init(allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();

    // A call whose result is checked against a concrete B8 return type must
    // conform (the descriptor-driven apply computes the callee's out type).
    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = ".f = \\(x: B8) B8 {x}\n.g = \\(x: B8) B8 {(f x)}\n" },
    };
    const output = try compileFiles(&store, &diags, files[0..]);
    _ = output;
    if (diags.count() > 0) {
        const rendered = try diags.render(allocator);
        defer allocator.free(rendered);
        std.debug.print("DIAGS:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), diags.count());
}

test "an inline main runs through the vm" {
    var r = Runner.init();
    defer r.deinit();

    // The inline lambda is promoted to the entrypoint Proc and executes like
    // a symbol-defined main would.
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    const pkg = try r.compilePackage(".B8 = (#Array #Bit 8)\n\\(x: B8) B8 {x}\n", &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    const init = try pkg.main(r.io(), std.testing.allocator, r.ro());

    const input = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 7));
    const result = try r.runProcSync(init, input);
    try expectValue(&r, result, u8, @as(u8, 7));
}

test "an inline main closure runs through the vm" {
    var r = Runner.init();
    defer r.deinit();

    // An inline lambda that references a def closes over nothing at top
    // level; its promotion to main strips the (empty) context.
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    const pkg = try r.compilePackage(".f = \\(x: B8) B8 {x}\n\\(x: B8) B8 {(f x)}\n", &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    const init = try pkg.main(r.io(), std.testing.allocator, r.ro());

    const input = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 9));
    const result = try r.runProcSync(init, input);
    try expectValue(&r, result, u8, @as(u8, 9));
}

test "a colon pair compiles as a two-field product" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The natural type of a pair is a two-field Product, and a type
    // application compiles the pair against the expected Product.
    _ = try compileSource(&d.store, &d.diags, ".f = \\() (#Product B8 B16) {((#Product B8 B16) 0: 300)}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "a bare colon pair takes its natural product type" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // `1: 2` has the natural type Product[Bit, Array[Bit, 2]].
    _ = try compileSource(&d.store, &d.diags, ".p = 1: 2\n.f = \\() (#Product Bit (#Array Bit 2)) {p}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "a tuple against a product compiles positionally" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // Tuples pack in declaration order.
    _ = try compileSource(&d.store, &d.diags, ".f = \\() (#Product B8 B16) {((#Product B8 B16) {7, 300})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "a tuple with a mismatched arity against a product records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() (#Product B8 B16) {((#Product B8 B16) {300, 7, 9})}\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
    _ = output;
}

test "a symbol-keyed value against a sum records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() (#Sum B8 Unit) {((#Sum B8 Unit) x: 7)}\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a sum literal's key is the active case's index: 0: value", d.diags.items.items[0].msg);
    _ = output;
}

test "a sum value written as a body pair compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // `{0: 5}` is a body whose single expression is the pair; against the
    // expected sum it lowers as a sum literal.
    _ = try compileSource(&d.store, &d.diags, ".f = \\() (#Sum B8 Unit) {{0: 5}}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "a struct type member access evaluates to the field's AnyType" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // S.x is the field's type, usable in a type application.
    _ = try compileSource(&d.store, &d.diags, ".S = (#Struct {.x = B8 .y = B16})\n.f = \\() B8 {(S.x 7)}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "a tagged union type member access evaluates to the case's AnyType" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".U = (#TaggedUnion {.n = B8})\n.f = \\() B8 {(U.n 7)}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "a tuple against a struct records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".S = (#Struct {.x = B8 .y = B16})\n.f = \\() S {(S {1, 2})}\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a struct value is a body whose exports name the fields: {.field = value}", d.diags.items.items[0].msg);
    _ = output;
}

test "an untyped pair records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() AnyValue {(AnyValue {0: 1})}\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
    _ = output;
}

test "a bare symbol table at a struct-typed parameter compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The declared parameter type anchors the literal: the fields are
    // matched by name, order-independently, and widened to the struct's
    // layout — no type annotation needed.
    _ = try compileSource(&d.store, &d.diags, ".S = (#Struct {.x = B8 .y = B16})\n" ++
        ".f = \\(s: S) B8 {s.x}\n" ++
        ".g = \\() B8 {(f {.y = 2 .x = 1})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "a bare symbol table at a struct-typed def body compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A def body's bare table is typed by its declared struct return.
    _ = try compileSource(&d.store, &d.diags, ".S = (#Struct {.x = B8 .y = B16})\n" ++
        ".mk = \\() S { {.y = 2 .x = 1} }\n" ++
        ".f = \\() B8 { s = (mk) s.x }\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "a one-parameter proc with a product-typed parameter is callable" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A proc whose single parameter is itself a multi-field Product is not
    // mistaken for a multi-parameter proc: the whole input descriptor is the
    // parameter's type.
    _ = try compileSource(&d.store, &d.diags, ".CSpec = (#Product B8 B16)\n" ++
        ".f = \\(c: CSpec) B8 {(c 0)}\n" ++
        ".g = \\(c: CSpec) AnyValue {(#anyValue (f c))}\n" ++
        ".h = \\() AnyValue {(#anyValue (f (CSpec {1, 2})))}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "listlen returns the number of list elements" {
    var r = Runner.init();
    defer r.deinit();

    // A String is a List[Byte], so listlen reads its length through the
    // canonical cell cast.
    const proc_value = try r.compileSymbol(".f = \\(s: String) B32 {(#listlen s)}\n", "f");
    const s = try myc.String.init(r.io(), r.wo(), "hello");
    const args = try myc.AnyValue.init(myc.String, r.io(), r.wo(), s);
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u32, 5);
}

test "#listlen of a non-list records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\() B32 {(#listlen 7)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("listlen requires a statically-known List", d.diags.items.items[0].msg);
}

test "cast of a struct to its base product yields the base product" {
    var r = Runner.init();
    defer r.deinit();

    // The cast result carries the target Product's static type, so the value
    // can cross a port boundary: the VM returns the base product and its
    // fields read positionally.
    const proc_value = try r.compileSymbol(".S = (#Struct {.a = B8 .b = B16})\n" ++
        ".mk = \\() S { {.a = 7 .b = 300} }\n" ++
        ".f = \\() (#Product B8 B16) {(#cast (#Product B8 B16) (mk))}\n", "f");

    const args = try myc.AnyValue.init(myc.Product(&.{}), r.io(), r.wo(), .{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    const P = myc.Product(&.{ u8, u16 });
    const want_val: P = .{ .data = .{ .@"0" = @as(u8, 7), .@"1" = @as(u16, 300) } };
    try expectValue(&r, result, P, want_val);
}

test "#Base of a #Struct resolves to its base product" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The base of a Struct Distinct is the Product of its fields (in
    // declaration order), so (#Base S) is a usable type expression: both a
    // def alias and a direct annotation resolve it, and a tuple compiles
    // against it positionally.
    _ = try compileSource(&d.store, &d.diags, ".S = (#Struct {.a = B8 .b = B16})\n" ++
        ".P = (#Base S)\n" ++
        ".f = \\() P {(P {7, 300})}\n" ++
        ".g = \\() (#Base S) {((#Base S) {7, 300})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "#Base of a #TaggedUnion resolves to its base sum" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The base of a TaggedUnion Distinct is the Sum of its cases, so a
    // numeral-keyed value compiles against (#Base U).
    _ = try compileSource(&d.store, &d.diags, ".U = (#TaggedUnion {.n = B8 .u = Unit})\n" ++
        ".B = (#Base U)\n" ++
        ".f = \\() B {(B {0: 7})}\n" ++
        ".g = \\() (#Base U) {((#Base U) {0: 7})}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "#Base of a #Struct boxes the base descriptor as an AnyType" {
    var r = Runner.init();
    defer r.deinit();

    // In value position (#Base S) is an AnyType value carrying the base
    // descriptor: unwrapping it against the base Product yields the same
    // descriptor as #anyType of that Product.
    const proc_value = try r.compileSymbol(
        \\.S = (#Struct {.a = B8 .b = B16})
        \\.f = \() Bit { (#eq (#unwrap (#Product B8 B16) (#Base S)) (#unwrap (#Product B8 B16) (#anyType (#Product B8 B16)))) }
        \\
    , "f");

    const args = try myc.AnyValue.init(myc.Product(&.{}), r.io(), r.wo(), .{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, bool, true);
}

test "#Base of a non-Distinct type records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".B = (#Base B8)\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("invalid type expression", d.diags.items.items[0].msg);
}

test "base of a struct yields the base product" {
    var r = Runner.init();
    defer r.deinit();

    // #base drops a Distinct's mark: a Struct value becomes its base
    // Product, carrying the base's static type.
    const proc_value = try r.compileSymbol(".S = (#Struct {.a = B8 .b = B16})\n" ++
        ".mk = \\() S { {.a = 7 .b = 300} }\n" ++
        ".f = \\() (#Product B8 B16) {(#base (mk))}\n", "f");

    const args = try myc.AnyValue.init(myc.Product(&.{}), r.io(), r.wo(), .{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    const P = myc.Product(&.{ u8, u16 });
    const want_val: P = .{ .data = .{ .@"0" = @as(u8, 7), .@"1" = @as(u16, 300) } };
    try expectValue(&r, result, P, want_val);
}

test "base of a tagged union yields the base sum" {
    var r = Runner.init();
    defer r.deinit();

    // A #TaggedUnion's base is its Sum: the active case reads positionally
    // and #which returns its index.
    const src = ".U = (#TaggedUnion {.n = B8 .u = Unit})\n" ++
        ".mk = \\() U { {.n = 42} }\n" ++
        ".f = \\() B8 {((#base (mk)) 0)}\n" ++
        ".g = \\() B32 {(#which (#base (mk)))}\n";
    const proc_value = try r.compileSymbol(src, "f");
    const which_value = try r.compileSymbol(src, "g");

    const args = try myc.AnyValue.init(myc.Product(&.{}), r.io(), r.wo(), .{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u8, 42);

    const which = try r.runProcSync(which_value, args);
    try expectValue(&r, which, u32, 0);
}

test "base of a non-Distinct value records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\() B8 {(#base 7)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("base requires a statically-known Distinct value", d.diags.items.items[0].msg);
}

test "a typed task wrapper casts its struct task to the base product" {
    var r = Runner.init();
    defer r.deinit();

    // The build.spawn wrapper shape: a typed task flows into an AnyValue
    // slot, cast to its base Product so the erased cell carries the plain
    // Product descriptor (the shape the host's unwrapAnyValue expects).
    const proc_value = try r.compileSymbol(".FileTask = (#Struct {.urls  = (#List String) .hash  = B256 .algo  = String})\n" ++
        ".mkTask = \\(op : String, input : AnyValue) (#Struct {.op_name  = String .input  = AnyValue}) { {.op_name  = op .input  = input} }\n" ++
        ".f = \\(task : FileTask) AnyValue {(#anyValue (#cast (#Product String AnyValue) (mkTask \"download.file\" (#anyValue (#cast (#Product (#List String) B256 String) task)))))}\n", "f");

    const url = try myc.String.init(r.io(), r.wo(), "https://example.com/a.tar");
    const urls = try myc.List(myc.String).initPacked(r.io(), std.testing.allocator, r.wo(), &.{url});
    const hash: myc.Array(myc.Bit, 256) = 0xb5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5b5;
    const FileTask = myc.Product(&.{ myc.List(myc.String), myc.Array(myc.Bit, 256), myc.String });
    const task: FileTask = .{ .data = .{
        .@"0" = urls,
        .@"1" = hash,
        .@"2" = try myc.String.init(r.io(), r.wo(), "sha256"),
    } };
    const input = try myc.AnyValue.init(FileTask, r.io(), r.wo(), task);
    const result = try unwrapErased(&r, try r.runProcSync(proc_value, input));

    // The cast result's static type is the base Task product, so the value
    // crossing the port carries the plain Product descriptor (the shape the
    // host's unwrapAnyValue expects). The def returns AnyValue, so the
    // result is a real erased cell wrapping that Product.
    try std.testing.expectEqual(myc.Type2.Product(2), result._type.type2);
    var ht = try myc.ManagedType.init(r.io(), std.testing.allocator, r.ro(), result._type);
    defer ht.deinit();
    try std.testing.expect(ht.x == .product);
    try std.testing.expectEqual(@as(usize, 2), ht.x.product.len);
}

test "test directive registers a prefixed name in tests and ns" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "(#test \"example A\" \\() Unit {42})\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());

    // The test's name is test/<description>, exported in the namespace under
    // that name, and its value is a Proc.
    const entries = try zmyc.unmarshal([]myccanon.NSEntry, std.testing.allocator, std.testing.io, d.store.ro(), output.ns);
    defer std.testing.allocator.free(entries);
    var found = false;
    for (entries) |e| {
        const key = try zmyc.unmarshal([]const u8, std.testing.allocator, std.testing.io, d.store.ro(), e.key);
        defer std.testing.allocator.free(key);
        if (std.mem.eql(u8, key, "test/example A")) {
            try std.testing.expectEqual(.PROC, e.value._type.type2.code);
            found = true;
        }
    }
    try std.testing.expect(found);
}

test "test directive with a non-constant description records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, "(#test missing \\() Unit {42})\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("test description must be a compile-time String", d.diags.items.items[0].msg);
}

test "test directive with a non-#Proc body records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, "(#test \"bad\" 42)\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("test body must be a #Proc", d.diags.items.items[0].msg);
}

test "test directive with wrong arity records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, "(#test \"only description\")\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("test takes a description and a proc", d.diags.items.items[0].msg);
}

test "panic compiles as a bottom-typed body under AnyValue" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A panic's static type is the empty Sum (bottom); under an AnyValue
    // declared out it is erased into a real AnyValue cell like any other
    // concrete result. (A panic cannot satisfy a concrete declared out.)
    const output = try compileSource(&d.store, &d.diags, ".f = \\() AnyValue {(#anyValue (#panic \"boom\"))}\n");

    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "panic with a concrete payload faults the application" {
    var r = Runner.init();
    defer r.deinit();

    // The payload is not an AnyValue, so the panic site erases it into one
    // before the PANIC reaches the VM; the application then faults instead of
    // failing to lower (the operand must lower as an AnyValue cell).
    const proc_value = try r.compileSymbol(".f = \\() AnyValue {(#anyValue (#panic 42))}\n", "f");
    const args = try myc.AnyValue.init(myc.Unit, r.io(), r.wo(), myc.Unit{ .data = .{} });
    try std.testing.expectError(error.Faulted, r.applyWrapped(proc_value, args));
}

test "#brace catches a panic as case 1 of the Sum" {
    var r = Runner.init();
    defer r.deinit();

    // boom panics with a String; #brace turns the fault into case 1 of the
    // result Sum, so the application halts normally with the panic payload.
    const src =
        "boom = \\() Empty {(#panic \"boom\")}\n" ++
        ".f = \\() (#Sum Empty AnyValue) {(#brace boom)}\n";
    const proc_value = try r.compileSymbol(src, "f");
    const args = try myc.AnyValue.init(myc.Unit, r.io(), r.wo(), myc.Unit{ .data = .{} });
    const result = try r.runProc(proc_value, args);

    const Out = myc.Sum(&.{ myc.Sum(&.{}), myc.AnyValue });
    const payload = try myc.AnyValue.init(myc.String, r.io(), r.wo(), try myc.String.init(r.io(), r.wo(), "boom"));
    try expectValue(&r, result, Out, Out.init(myc.AnyValue, 1, payload));
}

test "#brace returns case 0 on a normal return" {
    var r = Runner.init();
    defer r.deinit();

    const src =
        "ok = \\() B32 {48879}\n" ++
        ".f = \\() (#Sum B32 AnyValue) {(#brace ok)}\n";
    const proc_value = try r.compileSymbol(src, "f");
    const args = try myc.AnyValue.init(myc.Unit, r.io(), r.wo(), myc.Unit{ .data = .{} });
    const result = try r.runProc(proc_value, args);

    const Out = myc.Sum(&.{ u32, myc.AnyValue });
    try expectValue(&r, result, Out, Out.init(u32, 0, 0xBEEF));
}

test "#brace passes arguments through to the callee" {
    var r = Runner.init();
    defer r.deinit();

    // add1 doubles its input; the brace result's case 0 holds 42.
    const src =
        "add1 = \\(x: B32) B32 {(#add x x)}\n" ++
        ".f = \\() (#Sum B32 AnyValue) {(#brace add1 21)}\n";
    const proc_value = try r.compileSymbol(src, "f");
    const args = try myc.AnyValue.init(myc.Unit, r.io(), r.wo(), myc.Unit{ .data = .{} });
    const result = try r.runProc(proc_value, args);

    const Out = myc.Sum(&.{ u32, myc.AnyValue });
    try expectValue(&r, result, Out, Out.init(u32, 0, 42));
}

test "#brace returns a List result as case 0" {
    var r = Runner.init();
    defer r.deinit();

    // A String output is List-typed; the brace packs the callee's list as
    // its canonical {ref, len} cell in case 0.
    const src =
        "hi = \\() String {\"hi\"}\n" ++
        ".f = \\() (#Sum String AnyValue) {(#brace hi)}\n";
    const proc_value = try r.compileSymbol(src, "f");
    const args = try myc.AnyValue.init(myc.Unit, r.io(), r.wo(), myc.Unit{ .data = .{} });
    const result = try r.runProc(proc_value, args);

    const Out = myc.Sum(&.{ myc.String, myc.AnyValue });
    const hi = try myc.String.init(r.io(), r.wo(), "hi");
    try expectValue(&r, result, Out, Out.init(myc.String, 0, hi));
}

test "#check passes and leaves the result alone" {
    var r = Runner.init();
    defer r.deinit();

    // A passing check is a Unit-valued statement, so the body's later
    // expression is still the result.
    const proc_value = try r.compileSymbol(".f = \\(x: B32) B32 { (#check (#eq x x)) x }\n", "f");
    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 0x1234));
    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 0x1234));
}

test "#check faults when its value is not true" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".f = \\(x: B32) B32 { (#check (#eq x 0)) x }\n", "f");
    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 5));
    try std.testing.expectError(error.Faulted, r.runProc(proc_value, args));
}

test "#check's fault payload is its source location" {
    var r = Runner.init();
    defer r.deinit();

    // The check sits on line 2, column 4 (two spaces, the paren, then #).
    const proc_value = try r.compileSymbol(".f = \\() Unit {\n  (#check 0)\n}\n", "f");
    const args = try myc.AnyValue.init(myc.Unit, r.io(), r.wo(), myc.Unit{ .data = .{} });
    const fault = (try r.applyWrappedFault(proc_value, args)).?;
    const want = try myc.String.init(r.io(), r.wo(), "a.sp:2:4");
    try expectValue(&r, fault, myc.String, want);
}

test "#check with two values compares them" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".f = \\(x: B32) Unit { (#check x 0) }\n", "f");
    const zero = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 0));
    _ = try r.runProc(proc_value, zero);
    const one = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 1));
    try std.testing.expectError(error.Faulted, r.runProc(proc_value, one));
}

test "#check with a Bit parameter compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The Bit annotation gives the parameter a statically-known one-bit
    // type, which the single-expression form requires.
    _ = try compileSource(&d.store, &d.diags, ".f = \\(ok: Bit) Unit {(#check ok)}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "#check in a discarded binding still faults" {
    var r = Runner.init();
    defer r.deinit();

    // `_ = expr` discards the value but must still run the expression's
    // effects: the check runs and faults even though nothing reads the
    // binding.
    const proc_value = try r.compileSymbol(".f = \\(x: B32) B32 { _ = (#check (#eq x 0)) x }\n", "f");
    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 5));
    try std.testing.expectError(error.Faulted, r.runProc(proc_value, args));
}

test "a discarded call still runs the callee's effects" {
    var r = Runner.init();
    defer r.deinit();

    // The callee faults through a #check; discarding the call's Unit result
    // must not drop the call.
    const proc_value = try r.compileSymbol(
        \\.g = \(x: B32) Unit { (#check (#eq x 0)) }
        \\.f = \(x: B32) B32 { _ = (g x) x }
        \\
    , "f");
    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 5));
    try std.testing.expectError(error.Faulted, r.runProc(proc_value, args));
}

test "a discarded #check in a struct value body still faults" {
    var r = Runner.init();
    defer r.deinit();

    // Struct value bodies allow no bare expressions, so `_ = expr` is the
    // statement form; its effects must run when the value is built.
    const proc_value = try r.compileSymbol(
        \\.S = (#Struct {.a = B8})
        \\.mk = \() S { _ = (#check 0) .a = 7 }
        \\.f = \() S { (mk) }
        \\
    , "f");
    const args = try myc.AnyValue.init(myc.Product(&.{}), r.io(), r.wo(), .{ .data = .{} });
    try std.testing.expectError(error.Faulted, r.runProcSync(proc_value, args));
}

test "a discarded #check in a tagged-union value body still faults" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.U = (#TaggedUnion {.n = B8 .u = Unit})
        \\.mk = \() U { _ = (#check 0) .n = 7 }
        \\.f = \() U { (mk) }
        \\
    , "f");
    const args = try myc.AnyValue.init(myc.Product(&.{}), r.io(), r.wo(), .{ .data = .{} });
    try std.testing.expectError(error.Faulted, r.runProcSync(proc_value, args));
}

test "#check on two different types records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B32) Unit {(#check x (B16 1))}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("compared values must have the same type", d.diags.items.items[0].msg);
}

test "#check on a non-Bit value records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B32) Unit {(#check x)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("#check's value must be a Bit", d.diags.items.items[0].msg);
}

test "#check with the wrong arity records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B32) Unit {(#check)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("#check takes a value, or two values of the same type", d.diags.items.items[0].msg);
}

test "#eq on two different types records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B32) Bit {(#eq x (B16 1))}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("compared values must have the same type", d.diags.items.items[0].msg);
}

test "#=> threads a value through procs" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".inc = \\(x: B32) B32 {(#add x 1)}\n.f = \\(x: B32) B32 {(#=> x inc inc)}\n", "f");
    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 5));
    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 7));
}

test "#=> widens literal data to the first proc's input" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(".inc = \\(x: B32) B32 {(#add x 1)}\n.f = \\() B32 {(#=> 5 inc)}\n", "f");
    const args = try myc.AnyValue.init(myc.Unit, r.io(), r.wo(), myc.Unit{ .data = .{} });
    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 6));
}

test "#=> accepts a closure step" {
    var r = Runner.init();
    defer r.deinit();

    // inc captures k, so it is a closure; the pipeline must supply its
    // context at the application.
    const proc_value = try r.compileSymbol(".f = \\() B32 { k = (B32 40) inc = \\(x: B32) B32 {(#add x k)} (#=> 2 inc) }\n", "f");
    const args = try myc.AnyValue.init(myc.Unit, r.io(), r.wo(), myc.Unit{ .data = .{} });
    const result = try r.runProc(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 42));
}

test "#=> with a mismatched step records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B32) B32 {(#=> x \\(y: B16) B16 {y})}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("argument type does not match the proc's declared parameter type", d.diags.items.items[0].msg);
}

test "#=> with a non-proc step records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B32) B32 {(#=> x 1)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("expected a proc with a statically-known type", d.diags.items.items[0].msg);
}

test "#=> with no procs records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B32) B32 {(#=> x)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("#=> takes a value and at least one proc", d.diags.items.items[0].msg);
}

test "#=> propagates each step's output type" {
    var r = Runner.init();
    defer r.deinit();

    // inc: B32 -> B32, w64: B32 -> B64; the chain's result is B64.
    const proc_value = try r.compileSymbol(".inc = \\(x: B32) B32 {(#add x 1)}\n.w64 = \\(x: B32) B64 {(#concat x x)}\n.f = \\(x: B32) B64 {(#=> x inc w64)}\n", "f");
    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 5));
    const result = try r.runProc(proc_value, args);
    // concat(6, 6) puts the left operand in the low 32 bits.
    try expectValue(&r, result, u64, @as(u64, 6) | (@as(u64, 6) << 32));
}

test "#check that fails during constant folding records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // A def's value is evaluated at compile time, so a failing check there
    // is a compile error rather than a runtime fault.
    _ = try compileSource(&d.store, &d.diags, ".x = (#check 0)\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("the program faulted", d.diags.items.items[0].msg);
}

/// any_type_bytes is the tight byte length of an AnyType value.
const any_type_bytes = (@bitSizeOf(myc.AnyType) + 7) / 8;

/// typeDefAnyType fetches a def's namespace value and unwraps the AnyType it
/// carries (the same unwrap resolveTypeSym applies to cross-package aliases).
fn typeDefAnyType(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, ns: myccanon.NS, name: []const u8) !?myc.AnyType {
    const v = (try myccanon.nsGet(io, alloc, ro, ns, name)) orelse return null;
    if (v._type.type2 != myc.Type2.AnyType or v.ref.cid == 0) return null;
    var buf: [any_type_bytes]u8 = undefined;
    const n = try ro.get(io, v.ref.cid, &buf);
    if (n != any_type_bytes) return null;
    var at: myc.AnyType = undefined;
    @memcpy(std.mem.asBytes(&at)[0..any_type_bytes], &buf);
    return at;
}

test "#Struct and #TaggedUnion defs carry myccanon TypeInfo marks" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".Point = (#Struct {.x = B8 .y = B16})\n" ++
        ".Shape = (#TaggedUnion {.circle = B16 .square = B32})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());

    const ro = d.store.ro();
    const point_at = (try typeDefAnyType(std.testing.io, std.testing.allocator, ro, output.ns, "Point")) orelse return error.MissingDef;
    const point_d = try myc.load(myc.DistinctType, std.testing.io, ro, .{ .cid = point_at.ref.cid });
    try std.testing.expect(try myccanon.isStruct(point_d));
    try std.testing.expect(!try myccanon.isTaggedUnion(point_d));

    const shape_at = (try typeDefAnyType(std.testing.io, std.testing.allocator, ro, output.ns, "Shape")) orelse return error.MissingDef;
    const shape_d = try myc.load(myc.DistinctType, std.testing.io, ro, .{ .cid = shape_at.ref.cid });
    try std.testing.expect(!try myccanon.isStruct(shape_d));
    try std.testing.expect(try myccanon.isTaggedUnion(shape_d));

    // The mark round-trips as a TypeInfo: names in declaration order with
    // their base indices.
    const info = try myccanon.getTypeInfo(std.testing.io, std.testing.allocator, ro, point_d);
    defer myccanon.freeTypeInfo(std.testing.allocator, info);
    try std.testing.expectEqual(@as(usize, 2), info.fields.len);
    try std.testing.expectEqualStrings("x", info.fields[0].name);
    try std.testing.expectEqual(@as(u32, 0), info.fields[0].index);
    try std.testing.expectEqualStrings("y", info.fields[1].name);
    try std.testing.expectEqual(@as(u32, 1), info.fields[1].index);
    try std.testing.expectEqual(@as(?u32, null), info.fieldIndex("z"));
}

test "structs and tagged unions resolve from a foreign package" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();

    // Compile package "a" locally, then hand its Package to a second compile's
    // importer, so "a" is never compiled by that compiler: the types must be
    // discovered through the posted descriptors and their TypeInfo marks.
    const mod_a = try compileSource(&d.store, &d.diags, ".Point = (#Struct {.x = B8 .y = B16})\n" ++
        ".Shape = (#TaggedUnion {.circle = B16 .square = B32})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());

    var imports = compiler_mod.ImportMap.init(std.testing.allocator);
    defer imports.deinit();
    try imports.put("a", mod_a);

    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, imports, testMvm());
    defer compiler.deinit();
    const files = [_]spore.File{.{ .name = "b.sp", .contents = "a = (#import \"a\")\n" ++
        ".getx = \\(p: a.Point) B8 {p.x}\n" ++
        ".mk = \\() a.Point {(a.Point {.y = 2 .x = 1})}\n" ++
        ".circle = \\() a.Shape {(a.Shape {.circle = 7})}\n" ++
        ".rad = \\(s: a.Shape) B16 {s.circle}\n" ++
        ".bad = \\(p: a.Point) B8 {p.zed}\n" }};
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    _ = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], .{}, &diags);

    // Everything compiles except the unknown field, which is recorded as a
    // diagnostic and does not abort the compile.
    try std.testing.expectEqual(@as(usize, 1), diags.count());
}

test "evalScript evaluates an SExpr entry with a def" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    const v = try evalScript(&store, &diags, u8, ".f = \\() B8 {7}\n(f)\n");
    try std.testing.expectEqual(@as(u8, 7), v);
}

test "evalScript evaluates a literal entry" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    const v = try evalScript(&store, &diags, u8, "42\n");
    try std.testing.expectEqual(@as(u8, 42), v);
}

test "evalScript records diagnostics for a bad final expression" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    try std.testing.expectError(error.CompileFailed, evalScript(&store, &diags, u8, ".f = \\() B8 {missing}\n(f)\n"));
    try std.testing.expect(diags.count() > 0);
}

test "evalScript names an undefined symbol" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    try std.testing.expectError(error.CompileFailed, evalScript(&store, &diags, u8, ".f = \\() B8 {missing}\n(f)\n"));
    // The diagnostic names the symbol, not just the error.
    var found = false;
    for (diags.items.items) |d| {
        if (std.mem.indexOf(u8, d.msg, "undefined symbol 'missing'") != null) found = true;
    }
    try std.testing.expect(found);
}

test "evalScript names an undefined qualified symbol" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    // A call whose head is an unknown dotted name (an unimported package's
    // proc, say) and a bare qualified reference; both name the whole path.
    try std.testing.expectError(error.CompileFailed, evalScript(&store, &diags, u8, ".f = \\() B8 {a.b}\n.f2 = \\() B8 {(x.y 1)}\nf\n"));
    var named_ab = false;
    var named_xy = false;
    for (diags.items.items) |d| {
        if (std.mem.indexOf(u8, d.msg, "undefined symbol 'a.b'") != null) named_ab = true;
        if (std.mem.indexOf(u8, d.msg, "undefined symbol 'x.y'") != null) named_xy = true;
    }
    try std.testing.expect(named_ab);
    try std.testing.expect(named_xy);
}

test "#flatten concatenates a list of strings into a string" {
    var r = Runner.init();
    defer r.deinit();

    // The execs.want shape: (#flatten (#list ["want_" os "_" arch])).
    const proc_value = try r.compileSymbol(
        \\.name = \(os: String, arch: String) String {
        \\(#flatten (#list ["want_" os "_" arch]))
        \\}
        \\
    , "name");

    const P = myc.Product(&.{ myc.String, myc.String });
    const args = try myc.AnyValue.init(P, r.io(), r.wo(), P{ .data = .{
        .@"0" = try myc.String.init(r.io(), r.wo(), "linux"),
        .@"1" = try myc.String.init(r.io(), r.wo(), "amd64"),
    } });
    const result = try r.runProcSync(proc_value, args);

    const want = try myc.String.init(r.io(), r.wo(), "want_linux_amd64");
    try expectValue(&r, result, myc.String, want);
}

test "#flatten concatenates a list of lists" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.flat = \(xs: (#List (#List B32))) (#List B32) {
        \\(#flatten xs)
        \\}
        \\
    , "flat");

    const L32 = myc.List(u32);
    const inner = [_]L32{
        try L32.init(r.io(), r.wo(), &.{ 1, 2 }),
        try L32.init(r.io(), r.wo(), &.{3}),
        try L32.init(r.io(), r.wo(), &.{}),
    };
    const LL = myc.List(L32);
    const args = try myc.AnyValue.init(LL, r.io(), r.wo(), try LL.initPacked(r.io(), std.testing.allocator, r.wo(), inner[0..]));
    const result = try r.runProcSync(proc_value, args);

    const want = try L32.init(r.io(), r.wo(), &.{ 1, 2, 3 });
    try expectValue(&r, result, L32, want);
}

test "evalScript requires an entry expression" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    try std.testing.expectError(error.CompileFailed, evalScript(&store, &diags, u8, ".f = \\() B8 {1}\n"));
    try std.testing.expect(diags.count() > 0);
}

test "evalScript evaluates a list entry" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    const strs = try evalScript(&store, &diags, []const []const u8, "[\"a\", \"b\", \"c\"]\n");
    defer {
        for (strs) |s| std.testing.allocator.free(s);
        std.testing.allocator.free(strs);
    }
    try std.testing.expectEqual(@as(usize, 3), strs.len);
    try std.testing.expectEqualStrings("a", strs[0]);
    try std.testing.expectEqualStrings("b", strs[1]);
    try std.testing.expectEqualStrings("c", strs[2]);
}

test "evalScript evaluates a struct body" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    const Pair = struct { a: []const u8, b: []const u8 };
    // A struct result marshals as an annotated Distinct Struct, so its
    // value is a body whose exports name the fields.
    const p = try evalScript(&store, &diags, Pair, "{.a = \"x\" .b = \"y\"}\n");
    defer std.testing.allocator.free(p.a);
    defer std.testing.allocator.free(p.b);
    try std.testing.expectEqualStrings("x", p.a);
    try std.testing.expectEqualStrings("y", p.b);
}

test "evalScript assembles a struct from exported fields" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    // A body of assignments only (no trailing expression) is a value when
    // the expected type is a Distinct Struct: the exports name the fields.
    // This is the .want file shape: `.input`/`.do` naming a Target.
    const Target = struct { input: []const []const u8, do: []const u8 };
    const t = try evalScript(&store, &diags, Target,
        \\.input = ["build.zig", "stdlib/"]
        \\.do = "w"
        \\
    );
    defer {
        for (t.input) |n| std.testing.allocator.free(n);
        std.testing.allocator.free(t.input);
        std.testing.allocator.free(t.do);
    }
    try std.testing.expectEqual(@as(usize, 2), t.input.len);
    try std.testing.expectEqualStrings("build.zig", t.input[0]);
    try std.testing.expectEqualStrings("stdlib/", t.input[1]);
    try std.testing.expectEqualStrings("w", t.do);
}

test "evalScript compiles a body with type defs and import bindings" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    // An imported package exporting a named union type and a constructor
    // proc for it, like the want stdlib's build/paths package.
    const paths_src =
        \\.Set = (#TaggedUnion {.unit = String .prefix = String})
        \\.unit = \(x: String) Set {
        \\.unit = x
        \\}
        \\
    ;

    // The .want shape: import bindings and type defs lower compile-time;
    // the exports (`.input`/`.do`) compile against the Target's field types.
    const Spec = union(enum) { unit: []const u8, prefix: []const u8 };
    const Target = struct { input: []const Spec, do: u8 };
    const app_src =
        \\paths = (#import "paths")
        \\Spec = (#TaggedUnion {.unit = String .prefix = String})
        \\mkUnit = \(x: String) Spec {
        \\.unit = x
        \\}
        \\.input = [(mkUnit "build.zig")]
        \\.do = 7
        \\
    ;

    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    try json.writer.writeByte('{');
    try std.json.Stringify.value("paths/paths.sp", .{}, &json.writer);
    try json.writer.writeByte(':');
    try std.json.Stringify.value(paths_src, .{}, &json.writer);
    try json.writer.writeByte('}');
    const json_data = try json.toOwnedSlice();
    defer std.testing.allocator.free(json_data);

    var js = spore.JSONSource.init(json_data);
    var session = try spore.Session.init(std.testing.allocator, &.{js.source()}, .{ .store = store.rw() });
    defer session.deinit();
    const pkg = session.buildScript(Target, &diags, std.testing.io, std.testing.allocator, app_src) catch |err| switch (err) {
        error.NotImplemented => return error.SkipZigTest,
        else => |e| return e,
    };
    if (diags.count() > 0) return error.CompileFailed;
    const t = try spore.packageAsStruct(Target, &diags, std.testing.io, std.testing.allocator, std.testing.allocator, store.ro(), pkg);

    defer {
        for (t.input) |n| switch (n) {
            .unit, .prefix => |p| std.testing.allocator.free(p),
        };
        std.testing.allocator.free(t.input);
    }
    try std.testing.expectEqual(@as(usize, 1), t.input.len);
    try std.testing.expectEqualStrings("build.zig", t.input[0].unit);
    try std.testing.expectEqual(@as(u8, 7), t.do);
}

test "a package stores a trailing lambda's Proc under the empty key" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    const source = ".f = \\() B8 {7}\nf\n";
    const pkg = try compileSource(&store, &diags, source);
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    // The single unassigned expression is the package's `""` entry, a Proc.
    const entry = try pkg.main(std.testing.io, std.testing.allocator, store.ro());
    try std.testing.expectEqual(myc.TypeCode.PROC, entry._type.type2.code);
}

test "a package stores a non-proc trailing value as-is" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    const pkg = try compileSource(&store, &diags, "42\n");
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    const entry = try pkg.main(std.testing.io, std.testing.allocator, store.ro());
    try std.testing.expect(entry._type.type2.code != .PROC);
    // 42's natural type is the narrowest Array[Bit, n] that fits it.
    try std.testing.expectEqual(myc.TypeCode.ARRAY, entry._type.type2.code);
}

test "an SExpr entry is compiled to a Lazy" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    const pkg = try compileSource(&store, &diags, ".f = \\() B8 {7}\n(f)\n");
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    // An SExpr main is a Lazy whose output is AnyValue (the inferred result
    // erased), so a consumer can force it without knowing its type.
    const entry = try pkg.main(std.testing.io, std.testing.allocator, store.ro());
    try std.testing.expectEqual(myc.TypeCode.LAZY, entry._type.type2.code);
}

test "a package with only defs compiles without an entry" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    const pkg = try compileSource(&store, &diags, ".f = \\() B8 {1}\n");
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    try std.testing.expectError(error.NoMain, pkg.main(std.testing.io, std.testing.allocator, store.ro()));
}

test "#loop runs a finite state machine and returns the final state" {
    var r = Runner.init();
    defer r.deinit();

    // run(3): shouldRun(3)=1 -> 4; shouldRun(4)=1 -> 5; shouldRun(5)=0 -> 5.
    const proc_value = try r.compileSymbol(
        \\.cont = \(y: B8) Bit { (#xor (#eq y 5) 1) }
        \\.step = \(y: B8) B8 { (#match y { 3 => 4, 4 => 5 }) }
        \\.run = \(x: B8) B8 { (#loop x cont step) }
        \\
    , "run");

    const args = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 3));
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u8, @as(u8, 5));
}

test "#loop returns its init immediately when shouldRun is false" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.cont = \(y: B8) Bit { (#xor (#eq y 5) 1) }
        \\.step = \(y: B8) B8 { (#match y { 3 => 4, 4 => 5 }) }
        \\.run = \(x: B8) B8 { (#loop x cont step) }
        \\
    , "run");

    // shouldRun(5)=0, so the transition (which has no arm for 5) is never run.
    const args = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 5));
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u8, @as(u8, 5));
}

test "#loop accepts runtime proc values whose types are known" {
    var r = Runner.init();
    defer r.deinit();

    // runp takes the shouldRun/transition procs as parameters: the values are
    // runtime, but their Proc types are statically known.
    const proc_value = try r.compileSymbol(
        \\.cont = \(y: B8) Bit { (#xor (#eq y 5) 1) }
        \\.step = \(y: B8) B8 { (#match y { 3 => 4, 4 => 5 }) }
        \\.runp = \(x: B8, s: (#Proc B8 Bit), t: (#Proc B8 B8)) B8 { (#loop x s t) }
        \\.run2 = \(x: B8) B8 { (runp x cont step) }
        \\
    , "run2");

    const args = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 3));
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u8, @as(u8, 5));
}

test "#xor broadcasts over bit strings" {
    var r = Runner.init();
    defer r.deinit();

    // 12 xor 5 = 9, element-wise over the 8 bits of the operands.
    const proc_value = try r.compileSymbol(
        \\.f = \(x: B8) B8 { (#xor x 5) }
        \\
    , "f");

    const args = try myc.AnyValue.init(u8, r.io(), r.wo(), @as(u8, 12));
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u8, @as(u8, 9));
}

test "#xor rejects operands that do not match" {
    var r = Runner.init();
    defer r.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    // A B8 and a B16 cannot be xored element-wise.
    _ = r.compilePackage(".f = \\(x: B8, y: B16) B16 { (#xor x y) }\n", &diags) catch {};
    var found = false;
    for (diags.items.items) |d| {
        if (std.mem.indexOf(u8, d.msg, "xor requires two matching operands") != null) found = true;
    }
    try std.testing.expect(found);
}

test "#map over an Array maps in a loop scope" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.bump = \(x: B32) B32 { (#add x 1) }
        \\.f = \(u: Unit) (#Array B32 3) { (#map ((#Array B32 3) [1, 2, 3]) bump) }
        \\
    , "f");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    const want = myc.Array(u32, 3).init(.{ 2, 3, 4 });
    try expectValue(&r, result, myc.Array(u32, 3), want);
}

test "#map over a List loops and rebuilds the list in order" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.bump = \(x: B32) B32 { (#add x 1) }
        \\.f = \(u: Unit) (#List B32) { (#map ((#List B32) (#list [(B32 1), (B32 2), (B32 3)])) bump) }
        \\
    , "f");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    const want_items = [_]u32{ 2, 3, 4 };
    const want = try myc.List(u32).init(r.io(), r.wo(), want_items[0..]);
    try expectValue(&r, result, myc.List(u32), want);
}

test "#map on a non-container records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: (#Product B32 B32)) B32 { (#map x \\(y: B32) B32 {y}) }\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("map supports only known-size arrays and lists", d.diags.items.items[0].msg);
}

test "#filter over a List keeps matching elements in order" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.isTwo = \(x: B32) Bit { (#eq x 2) }
        \\.f = \(u: Unit) (#List B32) { (#filter ((#List B32) (#list [(B32 1), (B32 2), (B32 3), (B32 2)])) isTwo) }
        \\
    , "f");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    const want_items = [_]u32{ 2, 2 };
    const want = try myc.List(u32).init(r.io(), r.wo(), want_items[0..]);
    try expectValue(&r, result, myc.List(u32), want);
}

test "#filter uses a predicate that captures a parameter" {
    var r = Runner.init();
    defer r.deinit();

    // keep takes the predicate's threshold as a parameter; the inline lambda
    // closes over k, exercising the closure path through the filter engine.
    const proc_value = try r.compileSymbol(
        \\.keep = \(xs: (#List B32), k: B32) (#List B32) { (#filter xs \(x: B32) Bit { (#eq x k) }) }
        \\.f = \(u: Unit) (#List B32) { (keep ((#List B32) (#list [(B32 1), (B32 2), (B32 2), (B32 3)])) 2) }
        \\
    , "f");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    const want_items = [_]u32{ 2, 2 };
    const want = try myc.List(u32).init(r.io(), r.wo(), want_items[0..]);
    try expectValue(&r, result, myc.List(u32), want);
}

test "#filter on a non-list records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: (#Product B32 B32)) (#List B32) { (#filter x \\(y: B32) Bit {1}) }\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("filter supports only lists", d.diags.items.items[0].msg);
}

test "#filter requires a Bit predicate" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(u: Unit) (#List B32) { (#filter ((#List B32) (#list [(B32 1)])) \\(y: B32) B32 {y}) }\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("filter proc must return Bit", d.diags.items.items[0].msg);
}

test "#flatten concatenates an Array of Arrays" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.f = \(u: Unit) (#Array B32 6) { (#flatten ((#Array (#Array B32 2) 3) [[1, 2], [3, 4], [5, 6]])) }
        \\
    , "f");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    const want = myc.Array(u32, 6).init(.{ 1, 2, 3, 4, 5, 6 });
    try expectValue(&r, result, myc.Array(u32, 6), want);
}

test "#flatten concatenates a List of Lists" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.f = \(u: Unit) (#List B32) { (#flatten ((#List (#List B32)) [((#List B32) [1, 2]), ((#List B32) [3])])) }
        \\
    , "f");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    const want_items = [_]u32{ 1, 2, 3 };
    const want = try myc.List(u32).init(r.io(), r.wo(), want_items[0..]);
    try expectValue(&r, result, myc.List(u32), want);
}

test "#flatten on a non-nested container records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(u: Unit) (#List B32) { (#flatten ((#List B32) (#list [(B32 1)]))) }\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("flatten supports only arrays of arrays and lists of lists", d.diags.items.items[0].msg);
}

test "#loop with a B32 state uses the proc's declared B32 out type" {
    var r = Runner.init();
    defer r.deinit();

    // Counts 0 -> 9 by the add32 accelerator, stopping when x == 9. Exercises
    // the B32 return-type override (spore's own Proc descriptor would say
    // AnyValue for a bare `B32` return).
    const proc_value = try r.compileSymbol(
        \\.cont = \(x: B32) Bit { (#xor (#eq x 9) 1) }
        \\.step = \(x: B32) B32 { (#add x 1) }
        \\.run = \(x: B32) B32 { (#loop x cont step) }
        \\
    , "run");

    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 0));
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 9));
}

test "#map builds the zig mirror urls from a base list" {
    var r = Runner.init();
    defer r.deinit();

    // The dist.sp shape: a base-URL list mapped through a non-capturing
    // proc that appends "/" ++ tarballName (both defs, not captures).
    const proc_value = try r.compileSymbol(
        \\.tarballName = (String "zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz")
        \\.mirrors = ((#List String) ["https://a.example/zig", "https://b.example"])
        \\.urls = \() (#List String) { (#map mirrors \(m: String) String { (#concat (#concat m "/") tarballName) }) }
        \\
    , "urls");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    const items = [_]myc.String{
        try myc.String.init(r.io(), r.wo(), "https://a.example/zig/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz"),
        try myc.String.init(r.io(), r.wo(), "https://b.example/zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz"),
    };
    const want = try myc.List(myc.String).initPacked(r.io(), std.testing.allocator, r.wo(), items[0..]);
    try expectValue(&r, result, myc.List(myc.String), want);
}

test "nested #anyValue round-trips through #unwrap" {
    var r = Runner.init();
    defer r.deinit();

    // Three explicit wraps produce AnyValue-of-AnyValue-of-AnyValue; three
    // matching unwraps recover the original B32. Wrapping is unconditional,
    // so wrapping an already-AnyValue value nests.
    const proc_value = try r.compileSymbol(
        \\.f = \() B32 { (#unwrap B32 (#unwrap AnyValue (#unwrap AnyValue (#anyValue (#anyValue (#anyValue (B32 7))))))) }
        \\
    , "f");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 7));
}

test "#anyType and #unwrap compile a type descriptor round-trip" {
    var r = Runner.init();
    defer r.deinit();

    // #anyType boxes a type descriptor; #unwrap recovers that descriptor,
    // checked against the named type's Type2. Assert the program compiles
    // cleanly.
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    const pkg = try r.compilePackage(
        \\.f = \() AnyType { (#anyType B32) }
        \\.g = \() Unit { _ = (#unwrap B32 (#anyType B32)) 0 }
        \\
    , &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    _ = pkg;
}

test "#anyType and #unwrap assemble and recover the same descriptor" {
    var r = Runner.init();
    defer r.deinit();

    // Two independent #anyType/#unwrap round-trips must yield the same
    // descriptor: MAKE_ANYTYPE assembles the box from a Ref to B32's
    // descriptor and its Type2, and UNWRAP checks the Type2 and loads that
    // same descriptor. #eq compares the two descriptor values.
    const proc_value = try r.compileSymbol(
        \\.f = \() Bit { (#eq (#unwrap B32 (#anyType B32)) (#unwrap B32 (#anyType B32))) }
        \\
    , "f");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);

    // Bit is the proc's declared out type: a lone bit (bool on the Zig side).
    try expectValue(&r, result, bool, true);
}

test "#unwrap produces the descriptor of the named type" {
    var r = Runner.init();
    defer r.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    _ = try r.compilePackage(
        \\.f = \() Unit { _ = (#unwrap B32 (#anyType B32)) 0 }
        \\
    , &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
}

test "a capturing lambda becomes a closure value that can be called" {
    var r = Runner.init();
    defer r.deinit();

    // mk returns a closure that captures its parameter n; the caller applies
    // the returned closure to a different argument.
    const proc_value = try r.compileSymbol(
        \\.mk = \(n: B32) (#Closure B32 B32 B32) { \(x: B32) B32 { (#add x n) } }
        \\.f = \(u: Unit) B32 { ((mk 5) 7) }
        \\
    , "f");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 12));
}

test "a closure stored in a local can be called" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.f = \(u: Unit) B32 { n = (B32 40) add = \(x: B32) B32 { (#add x n) } (add 2) }
        \\
    , "f");

    const U = myc.Product(&.{});
    const args = try myc.AnyValue.init(U, r.io(), r.wo(), U{ .data = .{} });
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 42));
}

test "#map over a List adds a captured parameter to each element" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.f = \(xs: (#List B32), k: B32) (#List B32) { (#map xs \(x: B32) B32 { (#add x k) }) }
        \\
    , "f");

    const items = [_]u32{ 1, 2, 3 };
    const list = try myc.List(u32).init(r.io(), r.wo(), items[0..]);
    const In = myc.Product(&.{ myc.List(u32), u32 });
    const arg_val: In = .{ .data = .{ .@"0" = list, .@"1" = @as(u32, 10) } };
    const args = try myc.AnyValue.init(In, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    const want_items = [_]u32{ 11, 12, 13 };
    const want = try myc.List(u32).init(r.io(), r.wo(), want_items[0..]);
    try expectValue(&r, result, myc.List(u32), want);
}

test "#map over an Array adds a captured parameter to each element" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.f = \(xs: (#Array B32 3), k: B32) (#Array B32 3) { (#map xs \(x: B32) B32 { (#add x k) }) }
        \\
    , "f");

    const arr = myc.Array(u32, 3).init(.{ 1, 2, 3 });
    const In = myc.Product(&.{ myc.Array(u32, 3), u32 });
    const arg_val: In = .{ .data = .{ .@"0" = arr, .@"1" = @as(u32, 10) } };
    const args = try myc.AnyValue.init(In, r.io(), r.wo(), arg_val);
    const result = try r.runProcSync(proc_value, args);

    try expectValue(&r, result, myc.Array(u32, 3), myc.Array(u32, 3).init(.{ 11, 12, 13 }));
}

test "#loop uses a transition that captures a parameter" {
    var r = Runner.init();
    defer r.deinit();

    // Count from 0 to `k`, adding 1 each step while x != k. The transition
    // references x and k (both params of the enclosing proc), so it is a
    // closure; shouldRun also captures k.
    const proc_value = try r.compileSymbol(
        \\.f = \(k: B32) B32 {
        \\  stop = \(x: B32) Bit { (#xor (#eq x k) 1) }
        \\  step = \(x: B32) B32 { (#add x 1) }
        \\  (#loop (B32 0) stop step)
        \\}
        \\
    , "f");

    const args = try myc.AnyValue.init(u32, r.io(), r.wo(), @as(u32, 9));
    const result = try r.runProcSync(proc_value, args);
    try expectValue(&r, result, u32, @as(u32, 9));
}

test "capturing a variable with no known type records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = compileSource(&d.store, &d.diags, ".f = \\(x: (#Bogus)) B8 { _ = \\() B8 { x } 1 }\n") catch {};
    var found = false;
    for (d.diags.items.items) |dd| {
        if (std.mem.eql(u8, dd.msg, "cannot capture a variable whose type is not statically known")) found = true;
    }
    try std.testing.expect(found);
}

test "list literal rejects a same-width value of the wrong type" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // `script` is a zero-argument Proc () String; a Proc and a String are
    // both 288 bits, so wrapping it into the list's String element slot used to
    // bit-retype it silently, packing the Proc's AnyProg where the host decodes
    // a String (InvalidStringLength). The declared element type must be
    // enforced on every element, not just literals.
    _ = compileSource(&d.store, &d.diags, ".script = \\() String {\"echo hi\"}\n.f = \\() (#List String) {[script]}\n") catch {};
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
}

test "list literal accepts a zero-argument proc call element" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The corrected form applies the proc, producing a String element.
    _ = try compileSource(&d.store, &d.diags, ".script = \\() String {\"echo hi\"}\n.f = \\() (#List String) {[(script)]}\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "product literal rejects a same-width value of the wrong type" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The same guard applies to positional product literals.
    _ = compileSource(&d.store, &d.diags, ".script = \\() String {\"echo hi\"}\n.f = \\() (#Product String) {((#Product String) {script})}\n") catch {};
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
}

// ---------------------------------------------------------------------------
// Quote / #AST / #compileAST / #TypeOf / #TypeOfEval
// ---------------------------------------------------------------------------

const astvalue_mod = @import("astvalue.zig");

/// expectAst asserts that a compiled value's descriptor is exactly #AST.
fn expectAst(r: *Runner, av: myc.AnyValue) !void {
    const want = try astvalue_mod.anyType(r.io(), r.wo());
    try std.testing.expectEqual(want.type2, av._type.type2);
    try std.testing.expectEqual(want.ref.cid, av._type.ref.cid);
}

test "a quote evaluates to a value of the #AST type" {
    var r = Runner.init();
    defer r.deinit();
    const q = try r.compileSymbol(".q = 'foo\n", "q");
    try expectAst(&r, q);
}

test "quoting stops compilation: the quoted code is not compiled" {
    var r = Runner.init();
    defer r.deinit();
    // `missing` is undefined and `#panic` would fault if either were
    // compiled; the quote keeps them as data.
    const q = try r.compileSymbol(".q = '(#panic missing)\n", "q");
    try expectAst(&r, q);
    const q2 = try r.compileSymbol(".q = ''x\n", "q");
    try expectAst(&r, q2);
}

test "compileAST compiles a quoted SExpr at the call site" {
    var r = Runner.init();
    defer r.deinit();
    const x = try r.compileSymbol(".x = (#compileAST '(#add 1 2))\n", "x");
    try expectValue(&r, x, u32, 3);
}

test "compileAST splices a quoted body that reads call-site locals" {
    var r = Runner.init();
    defer r.deinit();
    const f = try r.compileSymbol(
        \\.f = \() B32 {
        \\  a = (B32 41)
        \\  q = '(#add a 1)
        \\  (#compileAST q)
        \\}
        \\
    , "f");
    const args = try myc.AnyValue.init(myc.Product(&.{}), r.io(), r.wo(), .{ .data = .{} });
    const result = try r.runProc(f, args);
    try expectValue(&r, result, u32, 42);
}

test "compileAST resolves an AST constant through a top-level def" {
    var r = Runner.init();
    defer r.deinit();
    const x = try r.compileSymbol(".q = '(B32 7)\n.x = (#compileAST q)\n", "x");
    try expectValue(&r, x, u32, 7);
}

test "compileAST of a runtime AST records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = compileSource(&d.store, &d.diags, ".f = \\(q: #AST) #AST { (#compileAST q) }\n") catch {};
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings(
        "#compileAST and #TypeOfEval need a compile-time AST: a quoted expression or a reference to one",
        d.diags.items.items[0].msg,
    );
}

test "#TypeOf returns the static type as an AnyType" {
    var r = Runner.init();
    defer r.deinit();
    const same = try r.compileSymbol(".same = (#eq (#TypeOf 1) (#anyType #Bit))\n", "same");
    try expectValue(&r, same, u1, 1);
}

test "#TypeOf uses the operand's natural width" {
    var r = Runner.init();
    defer r.deinit();
    const same = try r.compileSymbol(".same = (#eq (#TypeOf 123) (#anyType (#Array Bit 7)))\n", "same");
    try expectValue(&r, same, u1, 1);
}

test "#TypeOf of an #AST value is #AST, and bare #AST is the boxed type" {
    var r = Runner.init();
    defer r.deinit();
    const same = try r.compileSymbol(".same = (#eq (#TypeOf 'x) (#anyType #AST))\n", "same");
    try expectValue(&r, same, u1, 1);

    var r2 = Runner.init();
    defer r2.deinit();
    const bare = try r2.compileSymbol(".same = (#eq #AST (#anyType #AST))\n", "same");
    try expectValue(&r2, bare, u1, 1);
}

test "#TypeOfEval reports the type a quoted AST would compile to" {
    var r = Runner.init();
    defer r.deinit();
    const same = try r.compileSymbol(".same = (#eq (#TypeOfEval '(#add 1 2)) (#anyType B32))\n", "same");
    try expectValue(&r, same, u1, 1);

    var r2 = Runner.init();
    defer r2.deinit();
    const via_def = try r2.compileSymbol(".q = '(B32 9)\n.same = (#eq (#TypeOfEval q) (#anyType B32))\n", "same");
    try expectValue(&r2, via_def, u1, 1);
}

test "compileAST round trips a quoted string literal" {
    var r = Runner.init();
    defer r.deinit();
    // The quoted double-quoted literal keeps its escapes in the #AST value
    // and decodes them when compiled at the call site.
    const escaped = try r.compileSymbol(".same = (#eq (#compileAST '\"a\\nb\") \"a\\nb\")\n", "same");
    try expectValue(&r, escaped, u1, 1);

    var r2 = Runner.init();
    defer r2.deinit();
    // A backtick literal stays raw through the round trip.
    const raw = try r2.compileSymbol(".same = (#eq (#compileAST '`a\\nb`) `a\\nb`)\n", "same");
    try expectValue(&r2, raw, u1, 1);
}

// ---------------------------------------------------------------------------
// #macro: function macros over #AST
// ---------------------------------------------------------------------------

test "#macro splices its function's result at the call site" {
    var r = Runner.init();
    defer r.deinit();
    // The identity macro returns the form it was given; compiling that form
    // at the call site is what makes the call evaluate to 3.
    const x = try r.compileSymbol(".Id = (#macro \\(x: #AST) #AST { x })\n.x = (Id (#add 1 2))\n", "x");
    try expectValue(&r, x, u32, 3);
}

test "#macro receives the AST of a call-site local" {
    var r = Runner.init();
    defer r.deinit();
    const f = try r.compileSymbol(
        \\.Id = (#macro \(x: #AST) #AST { x })
        \\.f = \() B32 {
        \\  a = (B32 9)
        \\  (Id a)
        \\}
        \\
    , "f");
    const args = try myc.AnyValue.init(myc.Product(&.{}), r.io(), r.wo(), .{ .data = .{} });
    const result = try r.runProc(f, args);
    try expectValue(&r, result, u32, 9);
}

test "a zero-argument #macro can return a constant AST" {
    var r = Runner.init();
    defer r.deinit();
    const x = try r.compileSymbol(".Answer = (#macro \\() #AST { '(B32 42) })\n.x = (Answer)\n", "x");
    try expectValue(&r, x, u32, 42);
}

test "#macro can branch on the form it was given" {
    var r = Runner.init();
    defer r.deinit();
    // 5 is a Number (case 7) and foo is a Symbol (case 3), so the macro
    // returns 1 for the numeral and 0 otherwise.
    const src =
        \\.Kind = (#macro \(x: #AST) #AST {
        \\  (#match (#which x) {
        \\    7 => '(B32 1),
        \\    _ => '(B32 0),
        \\  })
        \\})
        \\.a = (Kind 5)
        \\.b = (Kind foo)
        \\
    ;
    const a = try r.compileSymbol(src, "a");
    try expectValue(&r, a, u32, 1);
    const b = try r.compileSymbol(src, "b");
    try expectValue(&r, b, u32, 0);
}

test "#macro takes a symbol naming a lambda def" {
    var r = Runner.init();
    defer r.deinit();
    const x = try r.compileSymbol(".F = \\(x: #AST) #AST { x }\n.Id = (#macro F)\n.x = (Id (#add 2 3))\n", "x");
    try expectValue(&r, x, u32, 5);
}

test "#macro argument arity is checked" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = compileSource(&d.store, &d.diags, ".Id = (#macro \\(x: #AST) #AST { x })\n.x = (Id 1 2)\n") catch {};
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("macro called with the wrong number of arguments", d.diags.items.items[0].msg);
}

test "#macro validation rejects a non-function" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = compileSource(&d.store, &d.diags, ".Bad = (#macro 5)\n") catch {};
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("#macro takes a function: a lambda or a symbol naming one", d.diags.items.items[0].msg);
}

test "#macro validation requires #AST parameters and return" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = compileSource(&d.store, &d.diags, ".Bad = (#macro \\(x: AnyValue) #AST { x })\n") catch {};
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a macro's parameters must be #AST", d.diags.items.items[0].msg);

    var d2 = fresh();
    defer d2.store.deinit();
    defer d2.diags.deinit();
    _ = compileSource(&d2.store, &d2.diags, ".Bad = (#macro \\(x: #AST) AnyValue { x })\n") catch {};
    try std.testing.expectEqual(@as(usize, 1), d2.diags.count());
    try std.testing.expectEqualStrings("a macro function must return #AST", d2.diags.items.items[0].msg);
}

test "#TypeOf sees through #post and #load" {
    var r = Runner.init();
    defer r.deinit();
    const post = try r.compileSymbol(".same = (#eq (#TypeOf (#post 1)) (#anyType (#Ref Bit)))\n", "same");
    try expectValue(&r, post, u1, 1);

    var r2 = Runner.init();
    defer r2.deinit();
    const load = try r2.compileSymbol(".same = (#eq (#TypeOf (#load (#post 1))) (#anyType Bit))\n", "same");
    try expectValue(&r2, load, u1, 1);
}

test "a function macro in a return annotation records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = compileSource(&d.store, &d.diags, ".Id = (#macro \\(x: #AST) #AST { x })\n.Bad = \\() (Id B8) { 1 }\n") catch {};
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a #macro function cannot be used in a return-type annotation yet", d.diags.items.items[0].msg);
}

test "an imported AST constant compiles at the importer's call site" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();

    // Package "leaf" exports a quote whose form references `a`; the importer
    // defines its own `a`, and #compileAST resolves the form there.
    const mod_leaf = try compileSource(&d.store, &d.diags, ".q = '(#add a 37)\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());

    var imports = compiler_mod.ImportMap.init(std.testing.allocator);
    defer imports.deinit();
    try imports.put("leaf", mod_leaf);

    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, imports, testMvm());
    defer compiler.deinit();
    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = "leaf = (#import \"leaf\")\n.a = (B32 37)\n.x = (#compileAST leaf.q)\n" },
    };
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    const pkg = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], .{}, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    const entries = try zmyc.unmarshal([]myccanon.NSEntry, std.testing.allocator, std.testing.io, d.store.ro(), pkg.ns);
    defer std.testing.allocator.free(entries);
    var found = false;
    for (entries) |e| {
        const key = try zmyc.unmarshal([]u8, std.testing.allocator, std.testing.io, d.store.ro(), e.key);
        defer std.testing.allocator.free(key);
        if (!std.mem.eql(u8, key, "x")) continue;
        found = true;
        try std.testing.expectEqual(@as(u32, 74), try zmyc.unwrapAnyValue(u32, std.testing.io, std.testing.allocator, d.store.ro(), e.value));
    }
    try std.testing.expect(found);
}

test "a script main can compile quoted ASTs through a Session" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const v = try evalScript(&d.store, &d.diags, u32, "(#add (#compileAST '(B32 1)) (#compileAST '(B32 41)))\n");
    try std.testing.expectEqual(@as(u32, 42), v);
}

test "a #AST return annotation carries through calls" {
    var r = Runner.init();
    defer r.deinit();
    const same = try r.compileSymbol(".f = \\() #AST { '(B32 1) }\n.same = (#eq (#TypeOf (f)) (#anyType #AST))\n", "same");
    try expectValue(&r, same, u1, 1);
}

test "a #cast of an imported Distinct struct body resolves its fields" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();

    const mod_p = try compileSource(&d.store, &d.diags, ".P = (#Struct {.x = B8 .y = B8})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());

    var imports = compiler_mod.ImportMap.init(std.testing.allocator);
    defer imports.deinit();
    try imports.put("p", mod_p);

    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, imports, testMvm());
    defer compiler.deinit();
    // The operand of #cast is a composite literal body. It has no statically
    // known type of its own: the cast target names its fields, so the body
    // must be compiled against the target Distinct. Before the fix it was
    // compiled with no expected type and failed with EmptyBody.
    const files = [_]spore.File{.{ .name = "a.sp", .contents =
        \\p = (#import "p")
        \\.f = \() p.P { (#cast p.P {.x = 3 .y = 4}) }
        \\
    }};
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    _ = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], .{}, &diags);
    if (diags.count() > 0) {
        const rendered = try diags.render(std.testing.allocator);
        defer std.testing.allocator.free(rendered);
        std.debug.print("CAST DIAGS:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), diags.count());
}

test "imported Distinct struct bodies compile in return position" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();

    const mod_vm = try compileSource(&d.store, &d.diags, ".Net = (#Struct {.n = B8})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());

    var imports = compiler_mod.ImportMap.init(std.testing.allocator);
    defer imports.deinit();
    try imports.put("vm", mod_vm);

    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, imports, testMvm());
    defer compiler.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents =
        \\vm = (#import "vm")
        \\.Local = (#Struct {.n = B8})
        \\.Body = \(n: Local) vm.Net { .n = n.n }
        \\.Cast = \(n: Local) vm.Net { (#cast vm.Net {.n = n.n}) }
        \\.Match = \(b: B8, n: Local) vm.Net {
        \\    (#match b {
        \\        0 => {.n = n.n},
        \\        _ => {.n = 0},
        \\    })
        \\}
        \\.MapBody = \(xs: (#List Local)) (#List vm.Net) {
        \\    (#map xs \(n: Local) vm.Net { .n = n.n })
        \\}
        \\.LitBody = \(n: Local) (#List vm.Net) {
        \\    [(Body n)]
        \\}
        \\.MatchList = \(b: B8, n: Local) (#List vm.Net) {
        \\    (#match b {
        \\        0 => [(Body n)],
        \\        _ => [],
        \\    })
        \\}
        \\
    }};
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    _ = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], .{}, &diags);
    if (diags.count() > 0) {
        const rendered = try diags.render(std.testing.allocator);
        defer std.testing.allocator.free(rendered);
        std.debug.print("IMPORT-DISTINCT DIAGS:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), diags.count());
}

test "a struct literal field with a mismatched layout is diagnosed, not an ICE" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // `b` has type B (16 bits) but field `.a` of S declares A (8 bits). The
    // compiler used to accept the coarse Distinct tag match, pack `b` into
    // the field slot at its own width, and then emit the struct's CAST with
    // the two sides at different sizes. The analyzer's checkCast rejected it
    // with `internal compiler error: node 14 (CAST): CastSizeMismatch`. Now
    // the size disagreement is caught during compilation and reported as an
    // ordinary type diagnostic.
    const src = ".A = (#Struct {.x = B8})\n" ++
        ".B = (#Struct {.x = B32})\n" ++
        ".S = (#Struct {.a = A})\n" ++
        ".f = \\() S { b = ((#Struct {.x = B32}) {.x = 7}) {.a = b} }\n";
    _ = try compileSource(&d.store, &d.diags, src);
    try std.testing.expect(d.diags.count() > 0);
    for (d.diags.items.items) |diag| {
        try std.testing.expect(!std.mem.startsWith(u8, diag.msg, "internal compiler error"));
    }
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
}

test "#cast of a differently-sized same-tag value is diagnosed, not an ICE" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // An explicit #cast between two Distincts of different sizes used to emit
    // a CAST the analyzer rejected with `node 14 (CAST): CastSizeMismatch`.
    // It is a type error, so it must be reported as one.
    const src = ".A = (#Struct {.x = B8})\n" ++
        ".B = (#Struct {.x = B32})\n" ++
        ".f = \\() A { b = ((#Struct {.x = B32}) {.x = 7}) (#cast A b) }\n";
    _ = try compileSource(&d.store, &d.diags, src);
    try std.testing.expect(d.diags.count() > 0);
    for (d.diags.items.items) |diag| {
        try std.testing.expect(!std.mem.startsWith(u8, diag.msg, "internal compiler error"));
    }
    try std.testing.expectEqualStrings("could not figure out how to compile into the desired type", d.diags.items.items[0].msg);
}

test "an imported Ref-bearing Struct literal compiles in return position" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The AMD64Task shape: a #Struct whose fields carry Refs, a #Sum over a
    // Ref, and #Lists of a #TaggedUnion with a Ref case. A proc that returns
    // the literal as a bare body must resolve the imported layout and build
    // the value at the declared field widths.
    const mod_vm = try compileSource(&d.store, &d.diags, ".FSDev = (#TaggedUnion {.snapshot = (#Ref B8) .drive = B64})\n" ++
        ".Net = (#Struct {.name = String})\n" ++
        ".AMD64Task = (#Struct {.kernel = (#Ref B8) .initrd = (#Sum Unit (#Ref B8)) .fs = (#List FSDev) .network = (#List Net)})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());

    var imports = compiler_mod.ImportMap.init(std.testing.allocator);
    defer imports.deinit();
    try imports.put("vm", mod_vm);
    var compiler = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, imports, testMvm());
    defer compiler.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents =
        \\vm = (#import "vm")
        \\.share = \(x: (#Ref B8)) vm.FSDev {.snapshot = x}
        \\.some = \(x: (#Ref B8)) (#Sum Unit (#Ref B8)) {((#Sum Unit (#Ref B8)) 1: x)}
        \\.f = \(x: (#Ref B8), names: (#List String)) vm.AMD64Task {
        \\    shares = (#flatten (#map names \(s: String) (#List vm.FSDev) {[(share x)]}))
        \\    boot = (some x)
        \\    {.kernel = x .initrd = boot .fs = (#concat [(share x)] shares) .network = (#map names \(s: String) vm.Net {(#cast vm.Net {.name = s})})}
        \\}
        \\
    }};
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    _ = try compiler.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], .{}, &diags);
    if (diags.count() > 0) {
        const rendered = try diags.render(std.testing.allocator);
        defer std.testing.allocator.free(rendered);
        std.debug.print("REF-STRUCT DIAGS:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), diags.count());
}

test "a nested proc returning an imported Struct maps through a List" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const mod_host = try compileSource(&d.store, &d.diags, ".NetBackend = (#TaggedUnion {.loopback = Unit .private = Unit .internet = (#Port Unit Unit) .log = (#Port Unit Unit)})\n");
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());

    var imports1 = compiler_mod.ImportMap.init(std.testing.allocator);
    defer imports1.deinit();
    try imports1.put("host", mod_host);
    var c1 = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, imports1, testMvm());
    defer c1.deinit();
    const vm_files = [_]spore.File{.{ .name = "vm.sp", .contents =
        \\host = (#import "host")
        \\.NetworkConfig = (#Struct {.name = String .backend = host.NetBackend})
        \\.AMD64Task = (#Struct {.kernel = (#Ref B8) .kargs = (#List String) .network = (#List NetworkConfig)})
        \\
    }};
    var vm_diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer vm_diags.deinit();
    const mod_vm = try c1.compile(std.testing.io, d.store.wo(), d.store.ro(), vm_files[0..], .{}, &vm_diags);
    try std.testing.expectEqual(@as(usize, 0), vm_diags.count());

    var imports2 = compiler_mod.ImportMap.init(std.testing.allocator);
    defer imports2.deinit();
    try imports2.put("host", mod_host);
    try imports2.put("vm", mod_vm);
    var c2 = try compiler_mod.Compiler.init(std.testing.allocator, compiler_mod.preamble, imports2, testMvm());
    defer c2.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents =
        \\host = (#import "host")
        \\vm = (#import "vm")
        \\.NetworkConfig = (#Struct {.name = String .backend = host.NetBackend})
        \\.CSpec = (#Struct {.kernel = (#Ref B8) .network = (#List NetworkConfig)})
        \\vmNet = \(n: NetworkConfig) vm.NetworkConfig { {.name = n.name .backend = n.backend} }
        \\vmNetworks = \(net: (#List NetworkConfig)) (#List vm.NetworkConfig) { (#map net \(n: NetworkConfig) vm.NetworkConfig {(vmNet n)}) }
        \\vmTask = \(cspec: CSpec) vm.AMD64Task { {.kernel = cspec.kernel .kargs = [] .network = (vmNetworks cspec.network)} }
        \\.vmRunTask = \(cspec: CSpec) vm.AMD64Task { (vmTask cspec) }
        \\
    }};
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    _ = try c2.compile(std.testing.io, d.store.wo(), d.store.ro(), files[0..], .{}, &diags);
    // The motivating shape: a proc whose bare literal body returns an
    // imported Struct (with a host TaggedUnion crossing through it), mapped
    // through a List into another imported Struct's field. It must compile at
    // the declared field widths.
    try std.testing.expectEqual(@as(usize, 0), diags.count());
}

test "recursive procs sharing a body but not an output type analyze independently" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // f1 and f2 have identical bytes (a SELF apply) and the same input type,
    // but different list outputs. SELF's type carries the declared output, so
    // the two programs must not share one analyzer cache entry. Before the
    // cache key included the output, the second proc reused the first's SELF
    // type and the program failed the checker as an internal compiler error.
    const src = ".f1 = \\(x: (#List B8)) (#List B8) { (#apply self x) }\n" ++
        ".f2 = \\(x: (#List B8)) (#List B16) { (#apply self x) }\n";
    _ = try compileSource(&d.store, &d.diags, src);
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "an unresolved parameter type unwraps into a concrete parameter" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // `id`'s annotation `Bogus` does not resolve, so the parameter is an
    // AnyValue cell (see declaredParamsAt). Passing that cell to `g`, whose
    // parameter is B32, must UNWRAP it to B32. Casting the 544-bit cell to a
    // 32-bit Product instead tripped mycelium's CastSizeMismatch as an
    // internal compiler error.
    const src = ".g = \\(id: B32) B32 { id }\n" ++
        ".f = \\(id: Bogus) B32 { (g id) }\n";
    _ = try compileSource(&d.store, &d.diags, src);
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}
