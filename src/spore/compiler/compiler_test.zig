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
        .files = &.{},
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

test "an inline main body referencing an undefined symbol records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, "\\() Unit {missing}\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("undefined symbol 'missing'", d.diags.items.items[0].msg);
    _ = output;
}

test "diagnostics resolve to file-line-column spans and render source excerpts" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const files = [_]spore.File{
        .{ .name = "a.sp", .contents = ".x = 1\n" },
        .{ .name = "b.sp", .contents = ".y = missing\n" },
    };
    _ = try compileFiles(&d.store, &d.diags, files[0..]);

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    const dg = d.diags.items.items[0];
    try std.testing.expectEqualStrings("undefined symbol 'missing'", dg.msg);
    try std.testing.expect(dg.file != null);
    const src = d.diags.files.items[dg.file.?];
    try std.testing.expectEqualStrings("b.sp", src.name);
    try std.testing.expectEqualStrings(".y = missing\n", src.contents);
    try std.testing.expectEqual(@as(u32, 1), dg.line_beg);
    try std.testing.expectEqual(@as(u32, 1), dg.col_beg);
    try std.testing.expectEqual(@as(u32, 1), dg.line_end);
    try std.testing.expectEqual(@as(u32, 13), dg.col_end);

    var out: std.Io.Writer.Allocating = .init(d.allocator);
    defer out.deinit();
    try d.diags.renderTo(&out.writer, .{});
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "b.sp:1:1-1:13: undefined symbol 'missing'") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ".y = missing") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "^^^^^^^^^^^^") != null);
}

test "diagnostic files stay sorted and existing file indices are remapped" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const ib = try d.diags.addFile("b.sp", "b\n");
    try d.diags.appendLocated("error in b", ib, 1, 1, 1, 2);
    const ia = try d.diags.addFile("a.sp", "a\n");
    try d.diags.appendLocated("error in a", ia, 1, 1, 1, 2);

    try std.testing.expectEqual(@as(usize, 2), d.diags.files.items.len);
    try std.testing.expectEqualStrings("a.sp", d.diags.files.items[0].name);
    try std.testing.expectEqualStrings("b.sp", d.diags.files.items[1].name);
    // The b diagnostic was added when b was index 0; inserting a before it
    // remaps b's index to 1.
    try std.testing.expectEqual(@as(?u32, 1), d.diags.items.items[0].file);
    try std.testing.expectEqual(@as(?u32, 0), d.diags.items.items[1].file);
}

test "the #main directive was removed" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, "(#main \\() Unit {42})\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("the #main directive was removed; a package's main is its single unassigned expression", d.diags.items.items[0].msg);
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

test "a body of only assignments records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags, ".f = \\() B8 { x = 42 }\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("a body must contain a final expression", d.diags.items.items[0].msg);
    try std.testing.expectEqual(@as(usize, 0), output.ns.len);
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

test "#modify overrides a struct field and checks its namespace" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags,
        \\.S = (#Struct {.a = B8 .b = B16})
        \\.f = \(s: S) S {(#modify s {.b = 300})}
        \\.g = \() S {(#modify {.a = 1 .b = 2} {.b = 300})}
        \\
    );
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "#modify requires a struct value" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\() B8 {0}\n" ++
        ".g = \\(x: B8) B8 {(#modify x {.a = 1})}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("#modify requires a #Struct value", d.diags.items.items[0].msg);
}

test "#modify rejects an undeclared field and a duplicate field" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".S = (#Struct {.a = B8})\n" ++
        ".f = \\() S {(#modify (S {.a = 1}) {.b = 2})}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("#modify names an undeclared field", d.diags.items.items[0].msg);

    var d2 = fresh();
    defer d2.store.deinit();
    defer d2.diags.deinit();
    _ = try compileSource(&d2.store, &d2.diags, ".S = (#Struct {.a = B8})\n" ++
        ".f = \\() S {(#modify (S {.a = 1}) {.a = 2 .a = 3})}\n");
    try std.testing.expectEqual(@as(usize, 1), d2.diags.count());
    try std.testing.expectEqualStrings("#modify names a field more than once", d2.diags.items.items[0].msg);
}

test "#modify requires a namespace body and two arguments" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".S = (#Struct {.a = B8})\n" ++
        ".f = \\(s: S) S {(#modify s 1)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("#modify requires a namespace of field overrides: {.field = value}", d.diags.items.items[0].msg);

    var d2 = fresh();
    defer d2.store.deinit();
    defer d2.diags.deinit();
    _ = try compileSource(&d2.store, &d2.diags, ".S = (#Struct {.a = B8})\n" ++
        ".f = \\(s: S) S {(#modify s)}\n");
    try std.testing.expectEqual(@as(usize, 1), d2.diags.count());
    try std.testing.expectEqualStrings("#modify takes an initial value and a namespace of fields to override", d2.diags.items.items[0].msg);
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

test "match case list rejects a repeated key" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: B8) B8 {(#match x { 0 => 10, 0 => 20 })}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("lookup table repeats a case key", d.diags.items.items[0].msg);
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

const SeqHandler = struct {
    count: usize = 0,
    reqs: [8]u32 = undefined,

    fn ask(ctx: *anyopaque, x: u32) anyerror!u32 {
        const h: *SeqHandler = @ptrCast(@alignCast(ctx));
        if (h.count < h.reqs.len) h.reqs[h.count] = x;
        h.count += 1;
        return x + 10;
    }
};

test "a repeated local binding is evaluated once" {
    var r = Runner.init();
    defer r.deinit();

    // x's binding performs an effect and is read twice by the result. A lazy
    // binding runs when first used, but only once: both reads must reuse the
    // cached value (old substitution re-ran the binding once per use).
    const proc_value = try r.compileSymbol(
        \\.f = \(port: (#Port B32 B32)) B32 {
        \\  x = (#interact port (B32 1))
        \\  (#add x x)
        \\}
        \\
    , "f");
    const args = try myc.AnyValue.init(myc.Port(u32, u32), r.io(), r.wo(), myc.Port(u32, u32){ .token = 0x55 });
    var handler = SeqHandler{};
    const result = try r.runProcWith(proc_value, args, u32, u32, .{ .userdata = &handler, .ask = SeqHandler.ask });
    try std.testing.expectEqual(@as(usize, 1), handler.count);
    try std.testing.expectEqual(@as(u32, 1), handler.reqs[0]);
    // 1 -> 11; add 11 + 11 = 22.
    try expectValue(&r, result, u32, @as(u32, 22));
}

test "a lazy local binding is not evaluated on paths that do not use it" {
    var r = Runner.init();
    defer r.deinit();

    const proc_value = try r.compileSymbol(
        \\.f = \(port: (#Port B32 B32), choose: B32) B32 {
        \\  x = (#interact port (B32 1))
        \\  (#match choose {
        \\    0 => x,
        \\    _ => (B32 0),
        \\  })
        \\}
        \\
    , "f");
    const PT = myc.Product(&.{ myc.Port(u32, u32), u32 });
    const port_tok = myc.Port(u32, u32){ .token = 0x77 };
    const args_skip = try myc.AnyValue.init(PT, r.io(), r.wo(), PT{ .data = .{ .@"0" = port_tok, .@"1" = 1 } });
    var handler = SeqHandler{};
    const skipped = try r.runProcWith(proc_value, args_skip, u32, u32, .{ .userdata = &handler, .ask = SeqHandler.ask });
    try std.testing.expectEqual(@as(usize, 0), handler.count);
    try expectValue(&r, skipped, u32, @as(u32, 0));

    // Taking the branch that reads x evaluates it once.
    const args_use = try myc.AnyValue.init(PT, r.io(), r.wo(), PT{ .data = .{ .@"0" = port_tok, .@"1" = 0 } });
    var handler2 = SeqHandler{};
    const used = try r.runProcWith(proc_value, args_use, u32, u32, .{ .userdata = &handler2, .ask = SeqHandler.ask });
    try std.testing.expectEqual(@as(usize, 1), handler2.count);
    try expectValue(&r, used, u32, @as(u32, 11));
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

test "SmallString decodes a double-quoted literal's escapes" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const v = try evalScript(&d.store, &d.diags, myccanon.MycSmallString, ".SS = (#Product (#Array Byte 31) (#Array Bit 5) (#Array Bit 3))\n(SS \"a\\x62c\")\n");
    const bytes = std.mem.asBytes(&v);
    try std.testing.expectEqualStrings("abc", bytes[0..3]);
    try std.testing.expectEqual(@as(u8, 3), bytes[31]);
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
    \\    (#match i {
    \\        len => {.nothing = {}},
    \\        _ => (#match (#listslot ns i) {
    \\            {name, 'v} => {.just = v},
    \\            _          => (#apply self ((#Product NS B32 String) {ns, (#add i 1), name})),
    \\        }),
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

test "#listlen of a non-list records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\() B32 {(#listlen 7)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("listlen requires a statically-known List", d.diags.items.items[0].msg);
}

test "#Base of a non-Distinct type records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".B = (#Base B8)\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("invalid type expression", d.diags.items.items[0].msg);
}

test "base of a non-Distinct value records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\() B8 {(#base 7)}\n");
    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("base requires a statically-known Distinct value", d.diags.items.items[0].msg);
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

test "a package with only defs compiles without an entry" {
    var store = stores.Mem.init(std.testing.allocator);
    defer store.deinit();
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();

    const pkg = try compileSource(&store, &diags, ".f = \\() B8 {1}\n");
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    try std.testing.expectError(error.NoMain, pkg.main(std.testing.io, std.testing.allocator, store.ro()));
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

test "#map on a non-container records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(x: (#Product B32 B32)) B32 { (#map x \\(y: B32) B32 {y}) }\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("map supports only known-size arrays and lists", d.diags.items.items[0].msg);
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

test "#flatten on a non-nested container records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".f = \\(u: Unit) (#List B32) { (#flatten ((#List B32) (#list [(B32 1)]))) }\n");

    try std.testing.expectEqual(@as(usize, 1), d.diags.count());
    try std.testing.expectEqualStrings("flatten supports only arrays of arrays and lists of lists", d.diags.items.items[0].msg);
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

// ---------------------------------------------------------------------------
// #macro: function macros over #AST
// ---------------------------------------------------------------------------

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

test "a lookup table coerces to an expected proc type" {
    var r = Runner.init();
    defer r.deinit();

    // The type application sets the table's in/out to B8, widening the case
    // literals; passing the table where a Proc[B8, B8] parameter is expected
    // coerces it the same way. The coerced proc takes a B8 cell directly.
    // Kept in Zig: a spore-level call of the coerced value hits an
    // ApplyInputMismatch in the internal checker.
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
    // ordinary type-expression and LUT-coercion paths. Kept in Zig: a
    // spore-level call of the coerced value hits an ApplyInputMismatch.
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

test "#brace returns a List result as case 0" {
    var r = Runner.init();
    defer r.deinit();

    // A String output is List-typed; the brace packs the callee's list as
    // its canonical {ref, len} cell in case 0. Kept in Zig: forcing it in a
    // testdata program hits error.NotImplemented (the Zig helper skips it).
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

test "a #match of a Unit literal and a Unit-returning call unifies" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // The empty `{}` arm is a Unit (empty product); the `del` call's declared
    // return is Unit, which the Unit convention lowers to an AnyValue. Before
    // the fix the two arms collided in UNITE with an internal UniteMismatch.
    const output = try compileSource(&d.store, &d.diags,
        \\.M = (Maybe B32)
        \\.del = \(x: B32) Unit { {} }
        \\.f = \(m: M) Unit {
        \\    _ = (#match (#which m) {
        \\        1 => (del (m 1)),
        \\        0 => {},
        \\    })
        \\    {}
        \\}
        \\
    );
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 3), output.ns.len);
}

test "an untyped struct literal binding lowers to an anonymous struct" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    // `s = {.x = "a"}` has no expected Distinct to name the layout; it must
    // lower as an anonymous Struct whose fields are the `.field` exports and
    // still support `.x` access by name.
    const output = try compileSource(&d.store, &d.diags,
        \\.f = \() Unit {
        \\    s = {.x = "a"}
        \\    (#check (#eq s.x "a"))
        \\}
        \\
    );
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 1), output.ns.len);
}

test "#match patterns bind TaggedUnion cases, fields and elements" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const output = try compileSource(&d.store, &d.diags,
        \\.M = (#TaggedUnion {.nothing = Unit .just = B32})
        \\.S = (#Struct {.x = B32 .y = B32})
        \\.f = \(m: M, s: S, l: (#List B32)) B32 {
        \\    a = (#match m {
        \\        {.just = 'v}   => v,
        \\        {.nothing = _} => (B32 0),
        \\        _              => (B32 0),
        \\    })
        \\    b = (#match s { {.x = 'x .y = 'y} => (#add x y) })
        \\    c = (#match l {
        \\        []         => (B32 0),
        \\        ['x, 'y]   => (#add x y),
        \\        _          => a,
        \\    })
        \\    (#add (#add a b) c)
        \\}
        \\
    );
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
    try std.testing.expectEqual(@as(usize, 3), output.ns.len);
}

test "a #match pattern on a non-Distinct records a diag" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = compileSource(&d.store, &d.diags,
        \\.f = \() B32 {
        \\    (#match 5 {
        \\        {.x = v} => v,
        \\        _        => 0,
        \\    })
        \\}
        \\
    ) catch {};
    var found = false;
    for (d.diags.items.items) |dd| {
        if (std.mem.eql(u8, dd.msg, "#match pattern requires a #Struct or #TaggedUnion input")) found = true;
    }
    try std.testing.expect(found);
}

test "Tree type resolves explicitly and via recursive alias sugar" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();

    _ = try compileSource(&d.store, &d.diags,
        \\.Explicit = (#Tree (#Sum Unit (#Product Bit (#Ref #Self))))
        \\.Implicit = (#Sum Unit (#Product Bit (#Ref Implicit)))
        \\.f = \(x: Explicit) B8 {1}
        \\.g = \(x: Implicit) B8 {1}
        \\
    );
    if (d.diags.count() > 0) {
        const rendered = try d.diags.render(d.allocator);
        defer d.allocator.free(rendered);
        std.debug.print("Tree diags:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "Tree rejects unbound #Self and direct #Tree #Self" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags, ".Bad = #Self\n");
    try std.testing.expect(d.diags.count() > 0);
    d.diags.deinit();
    d.diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(d.allocator));
    _ = try compileSource(&d.store, &d.diags, ".Bad = (#Tree #Self)\n");
    try std.testing.expect(d.diags.count() > 0);
}

test "Tree type application compiles a recursive value" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents =
        \\.List = (#Tree (#Sum Unit (#Product Bit (#Ref #Self))))
        \\.empty = (List 0: {})
        \\
    }};
    _ = compileFiles(&d.store, &d.diags, files[0..]) catch {};
    if (d.diags.count() > 0) {
        const rendered = try d.diags.render(d.allocator);
        defer d.allocator.free(rendered);
        std.debug.print("Tree value diags:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "Tree values round-trip through #post/#load and AnyValue" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    _ = try compileSource(&d.store, &d.diags,
        \\.List = (#Tree (#Sum Unit (#Product Bit (#Ref #Self))))
        \\.List2 = (#Tree (#Sum Unit (#Product Bit (#Ref List2))))
        \\.v = (List 0: {})
        \\.v2b = (List2 0: {})
        \\.r = (#post v)
        \\.v2 = (#load r)
        \\.v3 = (#unwrap List (#anyValue v))
        \\.M = (#Sum Unit (#Product Bit (#Ref M)))
        \\.vi = (M 0: {})
        \\
    );
    if (d.diags.count() > 0) {
        const rendered = try d.diags.render(d.allocator);
        defer d.allocator.free(rendered);
        std.debug.print("Tree post/unwrap diags:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "recursive struct alias supports field access and match" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents =
        \\.Node = (#Struct {.v = B8 .next = (#Sum Unit (#Ref Node))})
        \\.getV = \(x: Node) B8 {x.v}
        \\.getV2 = \(x: Node) B8 {(x 0)}
        \\.getV3 = \(x: Node) B8 {(#match x {{.v = 'v} => v})}
        \\
    }};
    _ = compileFiles(&d.store, &d.diags, files[0..]) catch {};
    if (d.diags.count() > 0) {
        const rendered = try d.diags.render(d.allocator);
        defer d.allocator.free(rendered);
        std.debug.print("Tree struct access diags:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "Tree struct type application compiles a value" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const files = [_]spore.File{.{ .name = "a.sp", .contents =
        \\.S = (#Tree (#Struct {.v = B8}))
        \\.s = (S {.v = 7})
        \\.getV = \(x: S) B8 {x.v}
        \\
    }};
    _ = compileFiles(&d.store, &d.diags, files[0..]) catch {};
    if (d.diags.count() > 0) {
        const rendered = try d.diags.render(d.allocator);
        defer d.allocator.free(rendered);
        std.debug.print("Tree struct value diags:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}

test "recursive FS union with Ref-boxed overlay layers compiles" {
    var d = fresh();
    defer d.store.deinit();
    defer d.diags.deinit();
    const files = [_]spore.File{.{ .name = "vmlike.sp", .contents =
        \\.FS = (#TaggedUnion {
        \\    .scratch  = B64
        \\    .snapshot = (#Ref Opaque)
        \\    .overlay  = FSOverlay
        \\    .port     = (#Port Unit Unit)
        \\    .cache    = (#Struct {.port = (#Port Unit Unit) .max_size = B64})
        \\})
        \\.FSOverlay = (#Struct {
        \\    .write = (#Ref FS)
        \\    .read  = (#Ref FS)
        \\})
        \\.scratchFS = \(size: B64) FS { {.scratch = size} }
        \\.snapshotFS = \(root: (#Ref Opaque)) FS { {.snapshot = root} }
        \\.overlayFS = \(read: FS, write: FS) FS {
        \\    {.overlay = (FSOverlay {.write = (#post write) .read = (#post read)})}
        \\}
        \\.ident = \(x: FS) FS { x }
        \\.call2 = \(read: FS, write: FS) FS { (overlayFS read write) }
        \\
    }};
    _ = compileFiles(&d.store, &d.diags, files[0..]) catch {};
    if (d.diags.count() > 0) {
        const rendered = try d.diags.render(d.allocator);
        defer d.allocator.free(rendered);
        std.debug.print("FS recursive diags:\n{s}\n", .{rendered});
    }
    try std.testing.expectEqual(@as(usize, 0), d.diags.count());
}
