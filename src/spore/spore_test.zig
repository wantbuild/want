const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs");
const spore = @import("root.zig");

test "builder builds a simple multi-file module" {
    // The Builder owns the loaded source FileSlices, so an arena is used to
    // release them all at once.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    // Build a wantfs.Root containing the sources.
    var w = wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "a.sp", 0o100644, "(#def Symbol1 \"hello from a.sp\")\n");
    try w.putFile(io, "b.sp", 0o100644, "(#def Symbol2 \"hello from b.sp\")\n");
    const root = try w.flush(io);

    // Set up the Builder backed by that Root.
    var wf = spore.WantFSSource.init(store.ro(), root);
    var builder = spore.Builder.init(allocator, &.{wf.source()});
    defer builder.deinit();

    const module = try buildExpectClean(&builder, &store, "");

    try std.testing.expectEqual(2, module.files.len);

    // Each file defined one symbol.
    try std.testing.expectEqual(@as(usize, 2), module.ns.len);
}

test "JSONSource resolves stdlib packages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const bits = try spore.StdLib.source().import(std.testing.io, allocator, "bits");
    // bits carries its source plus its _test.sp.
    try std.testing.expectEqual(@as(usize, 2), bits.len);
    try std.testing.expectEqualStrings("bits.sp", bits[0].name);
    try std.testing.expectEqualStrings(
        "(#def B8 (#Array #Bit 8))\n(#def B16 (#Array #Bit 16))\n(#def B32 (#Array #Bit 32))\n(#def B64 (#Array #Bit 64))\n",
        bits[0].contents,
    );
    try std.testing.expectEqualStrings("bits_test.sp", bits[1].name);
}

test "JSONSource selects a package directory's immediate children" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var src = spore.JSONSource.init("{\"pkg/a.sp\":\"A\",\"pkg/sub/b.sp\":\"B\",\"top.sp\":\"T\"}");
    const files = try src.source().import(std.testing.io, allocator, "pkg");
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("a.sp", files[0].name);
}

test "builder resolves imports and references alias definitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    const io = std.testing.io;

    // main.sp imports the stdlib "bits" package and aliases one of its symbols.
    var w = wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "main.sp", 0o100644, "(#import \"bits\")\n(#def B8 bits.B8)\n(#def Alias bits.B16)\n");
    const root = try w.flush(io);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var builder = spore.Builder.init(allocator, &.{wf.source()});
    defer builder.deinit();

    // The main module defines B8 and Alias, referencing symbols from the
    // imported bits package (added implicitly as the Builder's last source);
    // those aliases are bumped into this Module's NS.
    const module = try buildExpectClean(&builder, &store, "main.sp");
    try std.testing.expectEqual(@as(usize, 2), module.ns.len);

    // The imported bits package was compiled and cached too.
    const bits_mod = builder.modules.get("bits").?;
    try std.testing.expectEqual(@as(usize, 4), bits_mod.ns.len);
}

test "builder compiles the ns stdlib package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var builder = spore.Builder.init(allocator, &.{});
    defer builder.deinit();

    const module = try buildExpectClean(&builder, &store, "ns");
    // Entry, NS, getIdx and get are all defined.
    try std.testing.expectEqual(@as(usize, 4), module.ns.len);
}

test "lambda body calls an imported ns.get without a local alias" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();
    const io = std.testing.io;

    // main.sp imports the stdlib "ns" package and a lambda body calls
    // (ns.get ...) and annotates its parameter with ns.NS directly — no
    // top-level `(def ns_get ns.get)` alias. The call head resolves from the
    // file scope's imported `ns.get` entry.
    var w = wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "main.sp", 0o100644, "(#import \"ns\")\n(#def lookup \\{ns: ns.NS, name: String} (Maybe AnyValue) {\n    (ns.get ns name)\n})\n");
    const root = try w.flush(io);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var builder = spore.Builder.init(allocator, &.{wf.source()});
    defer builder.deinit();

    // Compiles cleanly: zero diagnostics.
    const module = try buildExpectClean(&builder, &store, "main.sp");
    try std.testing.expectEqual(@as(usize, 1), module.ns.len);
}

test "builder rejects import cycles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();
    const io = std.testing.io;

    var w = wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "a.sp", 0o100644, "(#import \"b.sp\")\n(#def A 1)\n");
    try w.putFile(io, "b.sp", 0o100644, "(#import \"a.sp\")\n(#def B 2)\n");
    const root = try w.flush(io);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var builder = spore.Builder.init(allocator, &.{wf.source()});
    defer builder.deinit();

    try std.testing.expectError(error.ImportCycle, buildExpectClean(&builder, &store, "a.sp"));
}

test "imported type alias resolves in a type position" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();
    const io = std.testing.io;

    // a defines a type alias; b imports it and references it (without a local
    // alias) in several type positions: as a List element, as a Sum case, and
    // as a lambda parameter annotation. The latter is the discriminator: x's
    // annotation only types it as a Product (so `(x 0)` compiles as a field
    // access) when a.SomeType actually resolves across the boundary — a broken
    // resolve leaves x untyped and records an "undefined symbol" diag.
    var w = wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "a/a.sp", 0o100644, "(#def SomeType (#Product B32))\n");
    try w.putFile(io, "b/b.sp", 0o100644, "(#import \"a\")\n" ++
        "(#def Use (#List a.SomeType))\n" ++
        "(#def MountSrc (#Sum { snapshot: a.SomeType, output: Unit }))\n" ++
        "(#def f \\{x: a.SomeType} B32 {(x 0)})\n");
    const root = try w.flush(io);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var builder = spore.Builder.init(allocator, &.{wf.source()});
    defer builder.deinit();

    // Compiles cleanly: zero diagnostics, and every def defined by b. Use and
    // MountSrc are exported as values whose dynamic type is an AnyType (see
    // addDef), so a.SomeType resolved across the package boundary.
    const module = try buildExpectClean(&builder, &store, "b");
    try std.testing.expectEqual(@as(usize, 3), module.ns.len);
}

test "cross-package typed product compiles cleanly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();
    const io = std.testing.io;

    // Package "a" defines types; package "b" imports them and uses a bare
    // name-keyed table against the imported Struct-typed return — the
    // cross-package type resolution path (layout rebuilt from the
    // descriptor's base + mark) must not integer-overflow.
    var w = wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "a/a.sp", 0o100644, "(#def FS (#Product))\n" ++
        "(#def MountSrc (#Sum {procfs: Unit, sysfs: Unit, fs: FS}))\n" ++
        "(#def Mount (#Struct {dst: String, src: MountSrc}))\n" ++
        "(#def CSpec (#Struct {init: FS, args: (#List String), env: (#List String), wd: String, mounts: (#List Mount)}))\n");
    try w.putFile(io, "b/b.sp", 0o100644, "(#import \"a\")\n" ++
        "(#def rootfs \\{img: a.FS} a.CSpec {\n" ++
        "    {\n" ++
        "        init   : img,\n" ++
        "        args   : [\"umoci\"],\n" ++
        "        env    : [\"PATH=/usr/bin\"],\n" ++
        "        wd     : \"/\",\n" ++
        "        mounts : [],\n" ++
        "    }\n" ++
        "})\n");
    const root = try w.flush(io);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var builder = spore.Builder.init(allocator, &.{wf.source()});
    defer builder.deinit();

    const module = try buildExpectClean(&builder, &store, "b");
    try std.testing.expectEqual(@as(usize, 1), module.ns.len);
}

/// buildExpectClean builds `path` via `builder`, requiring that no diagnostics
/// were produced. It owns the diagnostics buffer and returns the Module.
fn buildExpectClean(builder: *spore.Builder, store: *stores.Mem, path: []const u8) !spore.Module {
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    const mod = try builder.build(std.testing.io, store.ro(), store.wo(), path, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    return mod;
}

test "build_test includes _test.sp sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();
    const io = std.testing.io;

    // A package directory with a test file next to its source.
    var w = wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.startFile(io, "lib", 0o040000);
    try w.putFile(io, "lib/a.sp", 0o100644, "(#def X 1)\n");
    try w.putFile(io, "lib/a_test.sp", 0o100644, "(#test \"a\" \\{} Unit {42})\n");
    const root = try w.flush(io);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var builder = spore.Builder.init(allocator, &.{wf.source()});
    defer builder.deinit();

    // A regular build excludes the _test.sp file: only X is defined.
    const mod = try buildExpectClean(&builder, &store, "lib");
    try std.testing.expectEqual(@as(usize, 1), mod.ns.len);

    // build_test includes it: X plus the test's registered Proc.
    const test_mod = try buildExpectCleanTest(&builder, &store, "lib");
    // X plus the test/ Proc registered by the _test.sp file.
    try std.testing.expectEqual(@as(usize, 2), test_mod.ns.len);
}

/// buildExpectCleanTest is build_test with no diagnostics required.
fn buildExpectCleanTest(builder: *spore.Builder, store: *stores.Mem, path: []const u8) !spore.Module {
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    const mod = try builder.build_test(std.testing.io, store.ro(), store.wo(), path, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    return mod;
}

test "builder evalScript evaluates the last expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var builder = spore.Builder.init(allocator, &.{});
    defer builder.deinit();

    const v = try builder.evalScript(u8, std.testing.io, allocator, store.wo(), "(#def f \\{} B8 {7})\n(f)\n");
    try std.testing.expectEqual(@as(u8, 7), v);
}

test "builder evalScript resolves stdlib imports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var builder = spore.Builder.init(allocator, &.{});
    defer builder.deinit();

    const v = try builder.evalScript(u8, std.testing.io, allocator, store.wo(), "(#import \"bits\")\n(#def f \\{} bits.B8 {9})\n(f)\n");
    try std.testing.expectEqual(@as(u8, 9), v);
}

test "builder evalScript unmarshals a trailing list literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var builder = spore.Builder.init(allocator, &.{});
    defer builder.deinit();

    const strs = try builder.evalScript([]const []const u8, std.testing.io, allocator, store.wo(), "[\"a\", \"b\", \"c\"]\n");
    try std.testing.expectEqual(@as(usize, 3), strs.len);
    try std.testing.expectEqualStrings("a", strs[0]);
    try std.testing.expectEqualStrings("b", strs[1]);
    try std.testing.expectEqualStrings("c", strs[2]);
}
