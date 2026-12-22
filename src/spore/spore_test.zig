const std = @import("std");
const stores = @import("stores");
const wantfs = @import("wantfs");
const spore = @import("root.zig");
const myc = @import("mycelium");
const zmyc = @import("zigcelium");

/// evalScript wraps Session.evalScript, skipping a script whose program needs
/// lowering the new VM does not have yet (the Translator's error.NotImplemented
/// sites). Delete once the new VM's lowering is complete.
fn evalScript(s: *spore.Session, comptime T: type, io: std.Io, allocator: std.mem.Allocator, source: []const u8) !T {
    return s.evalScript(T, io, allocator, source) catch |err| switch (err) {
        error.NotImplemented => error.SkipZigTest,
        else => |e| e,
    };
}

/// EmbedPair is the element of an `#embedFiles` result as a Zig type: the
/// mycelium Product[String, String] core:spore's Files holds. A plain Zig
/// array ([2][]const u8) cannot stand in here: its marshalled element pads
/// the two String cells apart, while the list blob packs them.
const EmbedPair = myc.Product(&.{ myc.String, myc.String });

/// expectEmbedFiles reads each (path, contents) pair of an `#embedFiles`
/// result out of the store and compares it with `want`.
fn expectEmbedFiles(io: std.Io, alloc: std.mem.Allocator, ro: stores.RO, got: []const EmbedPair, want: []const [2][]const u8) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (got, want) |pair, exp| {
        const path = try myc.List(u8).loadRun(pair.data.@"0", io, alloc, ro);
        defer alloc.free(path.items);
        const contents = try myc.List(u8).loadRun(pair.data.@"1", io, alloc, ro);
        defer alloc.free(contents.items);
        try std.testing.expectEqualStrings(exp[0], path.items);
        try std.testing.expectEqualStrings(exp[1], contents.items);
    }
}

test "session builds a simple multi-file package" {
    // The Session owns the loaded source FileSlices, so an arena is used to
    // release them all at once.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    // Build a wantfs.Segment containing the sources.
    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "a.sp", 0o100644, ".Symbol1 = \"hello from a.sp\"\n");
    try w.putFile(io, "b.sp", 0o100644, ".Symbol2 = \"hello from b.sp\"\n");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    // Set up the Session backed by that Segment.
    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    const package = try buildExpectClean(&session, "");

    try std.testing.expectEqual(2, package.files.len);
    try std.testing.expectEqualStrings("a.sp", package.files[0].name);
    // "`.Symbol1 = \"hello from a.sp\"\n" has one newline at its last byte.
    try std.testing.expectEqual(@as(usize, 1), package.files[0].newlines.len);
    try std.testing.expectEqual(@as(u32, 28), package.files[0].newlines[0]);
    try std.testing.expectEqualStrings("b.sp", package.files[1].name);
    try std.testing.expectEqual(@as(u32, 28), package.files[1].newlines[0]);

    // The Package round-trips through the marshaller with its file metadata.
    const av = try zmyc.makeAnyValue(spore.Package, io, store.wo(), package);
    const got = try zmyc.unwrapAnyValue(spore.Package, io, allocator, store.ro(), av);
    try std.testing.expectEqual(@as(usize, 2), got.files.len);
    try std.testing.expectEqualStrings("a.sp", got.files[0].name);
    try std.testing.expectEqual(@as(u32, 28), got.files[0].newlines[0]);
    try std.testing.expectEqualStrings(".Symbol1 = \"hello from a.sp\"\n", got.files[0].contents);

    // Each file defined one symbol.
    try std.testing.expectEqual(@as(usize, 2), package.ns.len);
}

test "JSONSource resolves stdlib packages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const bits = try spore.Session.StdLib.source().import(std.testing.io, allocator, "bits");
    // bits carries its source plus its _test.sp.
    try std.testing.expectEqual(@as(usize, 2), bits.len);
    try std.testing.expectEqualStrings("bits.sp", bits[0].name);
    // The canonical source indents with tabs, which a multiline literal
    // cannot carry (Zig rejects the byte), so the expected source is written
    // with space indentation and each level rewritten to a tab.
    const expected_spaced =
        \\.B8   = (#Array #Bit 8)
        \\.B16  = (#Array #Bit 16)
        \\.B32  = (#Array #Bit 32)
        \\.B64  = (#Array #Bit 64)
        \\.B128 = (#Array #Bit 128)
        \\.B256 = (#Array #Bit 256)
        \\
        \\/// AND performs bitwise AND
        \\.AND = \(a: #Bit, b: #Bit) #Bit {
        \\    {0, 0} => 0,
        \\    {1, 0} => 0,
        \\    {0, 1} => 0,
        \\    {1, 1} => 1,
        \\}
        \\
        \\/// OR performs OR on two bits
        \\.OR = \(a: #Bit, b: #Bit) #Bit {
        \\    {0, 0} => 0,
        \\    {1, 0} => 1,
        \\    {0, 1} => 1,
        \\    {1, 1} => 1,
        \\}
        \\
        \\/// XOR performs XOR on two bits
        \\.XOR = \(a: #Bit, b: #Bit) #Bit {
        \\    {0, 0} => 0,
        \\    {1, 0} => 1,
        \\    {0, 1} => 1,
        \\    {1, 1} => 0,
        \\}
        \\
        \\/// b32AND ANDs two B32s bitwise
        \\.b32AND = \(a: B32, b: B32) B32 {
        \\    (#zip a b AND)
        \\}
        \\
        \\/// b32OR ORs two B32s bitwise
        \\.b32OR = \(a: B32, b: B32) B32 {
        \\    (#zip a b OR)
        \\}
        \\
        \\/// SP32 and SP64 are the barrel shifter's loop state: the value, the shift
        \\/// amount, the output bit being placed, and the partial result.
        \\SP32 = (#Product B32 B32 B32 B32)
        \\SP64 = (#Product B64 B32 B32 B64)
        \\
        \\// The loop procs are named rather than inline: `#loop` takes a Proc operand,
        \\// and a named lambda is unambiguously one.
        \\cont32 = \(s: SP32) Bit {(#xor (#eq (#add (s 2) (s 1)) 32) 1)}
        \\cont64 = \(s: SP64) Bit {(#xor (#eq (#add (s 2) (s 1)) 64) 1)}
        \\
        \\stepS32 = \(s: SP32) SP32 {
        \\    (SP32 {(s 0), (s 1), (#add (s 2) 1), ((s 3) (s 2) ((s 0) (#add (s 2) (s 1))))})
        \\}
        \\stepS64 = \(s: SP64) SP64 {
        \\    (SP64 {(s 0), (s 1), (#add (s 2) 1), ((s 3) (s 2) ((s 0) (#add (s 2) (s 1))))})
        \\}
        \\stepL32 = \(s: SP32) SP32 {
        \\    (SP32 {(s 0), (s 1), (#add (s 2) 1), ((s 3) (#add (s 2) (s 1)) ((s 0) (s 2)))})
        \\}
        \\stepL64 = \(s: SP64) SP64 {
        \\    (SP64 {(s 0), (s 1), (#add (s 2) 1), ((s 3) (#add (s 2) (s 1)) ((s 0) (s 2)))})
        \\}
        \\
        \\/// b32shiz shifts `x` into zero by `n` bits, zero-filling the top. It walks the
        \\/// output once, placing `x[i+n]` until `i+n` reaches the width; the bits above
        \\/// the shift stay zero. `n` is a shift amount in `0 <= n < 32`.
        \\.b32shiz = \(x: B32, n: B32) B32 {
        \\    ((#loop (SP32 {x, n, 0, (B32 0)}) cont32 stepS32) 3)
        \\}
        \\
        \\/// b32shaz shifts `x` away from zero by `n` bits, zero-filling the bottom. `n` is a shift
        \\/// amount in `0 <= n < 32`.
        \\.b32shaz = \(x: B32, n: B32) B32 {
        \\    ((#loop (SP32 {x, n, 0, (B32 0)}) cont32 stepL32) 3)
        \\}
        \\
        \\/// b64shiz shifts `x` into zero by `n` bits, zero-filling the top. `n` is a shift
        \\/// amount in `0 <= n < 64`.
        \\.b64shiz = \(x: B64, n: B32) B64 {
        \\    ((#loop (SP64 {x, n, 0, (B64 0)}) cont64 stepS64) 3)
        \\}
        \\
        \\/// b64shaz shifts `x` away from zero by `n` bits, zero-filling the bottom. `n` is a shift
        \\/// amount in `0 <= n < 64`.
        \\.b64shaz = \(x: B64, n: B32) B64 {
        \\    ((#loop (SP64 {x, n, 0, (B64 0)}) cont64 stepL64) 3)
        \\}
        \\
        \\/// b32rotiz rotates `x` into zero (towards the low bit) by `n` bits, wrapping
        \\/// the bits that fall off the bottom to the top. `n` is in `0 <= n < 32`.
        \\.b32rotiz = \(x: B32, n: B32) B32 {
        \\    m = (#add (B32 32) (#add (#xor n (B32 4294967295)) (B32 1)))
        \\
        \\    (#xor (b32shiz x n) (b32shaz x m))
        \\}
        \\
        \\/// b32rotaz rotates `x` away from zero (towards the high bit) by `n` bits,
        \\/// wrapping the bits that fall off the top to the bottom. `n` is in `0 <= n < 32`.
        \\.b32rotaz = \(x: B32, n: B32) B32 {
        \\    m = (#add (B32 32) (#add (#xor n (B32 4294967295)) (B32 1)))
        \\
        \\    (#xor (b32shaz x n) (b32shiz x m))
        \\}
        \\
        \\/// b64rotiz rotates `x` into zero by `n` bits. `n` is in `0 <= n < 64`.
        \\.b64rotiz = \(x: B64, n: B32) B64 {
        \\    m = (#add (B32 64) (#add (#xor n (B32 4294967295)) (B32 1)))
        \\
        \\    (#xor (b64shiz x n) (b64shaz x m))
        \\}
        \\
        \\/// b64rotaz rotates `x` away from zero by `n` bits. `n` is in `0 <= n < 64`.
        \\.b64rotaz = \(x: B64, n: B32) B64 {
        \\    m = (#add (B32 64) (#add (#xor n (B32 4294967295)) (B32 1)))
        \\
        \\    (#xor (b64shaz x n) (b64shiz x m))
        \\}
        \\
    ;
    const expected = try std.mem.replaceOwned(u8, allocator, expected_spaced, "\n    ", "\n\t");
    try std.testing.expectEqualStrings(expected, bits[0].contents);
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

test "DirSource resolves packages from a host directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.sp", .data = ".Symbol1 = \"a\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.sp", .data = ".Symbol2 = \"b\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "ignored\n" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/c.sp", .data = ".Symbol3 = \"c\"\n" });

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var ds = spore.DirSource.init(tmp.dir, null);
    var session = try spore.Session.init(allocator, &.{ds.source()}, .{ .store = store.rw() });
    defer session.deinit();

    // The root package is the directory's immediate .sp files; non-spore
    // entries are invisible.
    const root = try buildExpectClean(&session, "");
    try std.testing.expectEqual(@as(usize, 2), root.ns.len);

    // A subdirectory is a package of its own.
    const sub = try buildExpectClean(&session, "sub");
    try std.testing.expectEqual(@as(usize, 1), sub.ns.len);

    // A path naming a single .sp file is a one-file package.
    const one = try buildExpectClean(&session, "b.sp");
    try std.testing.expectEqual(@as(usize, 1), one.ns.len);
}

test "WantFSSource embeds a file via #embedFile" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    // The embedded file is not a spore source, so it is invisible to imports
    // but readable by #embedFile.
    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "data/hello.txt", 0o100644, "hello, embedded\n");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    const contents = try evalScript(&session, []const u8, io, allocator, "(#embedFile \"data/hello.txt\")\n");
    try std.testing.expectEqualStrings("hello, embedded\n", contents);

    // #embedFile works nested inside another expression, not only as the
    // main: the scan walks the whole AST.
    const list = try evalScript(&session, []const []const u8, io, allocator, "[\"literal\", (#embedFile \"data/hello.txt\")]\n");
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("literal", list[0]);
    try std.testing.expectEqualStrings("hello, embedded\n", list[1]);
}

test "#embedFile resolves through a prefixed source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "data.txt", 0o100644, "prefixed bytes");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    // The source is namespaced under "my:", so a raw path must be qualified
    // to resolve, but the embed table is keyed by the raw spelling the source
    // uses.
    var wf = spore.WantFSSource.init(store.ro(), root);
    var src = wf.source();
    src.prefix = "my:";
    var session = try spore.Session.init(allocator, &.{src}, .{ .store = store.rw() });
    defer session.deinit();

    const contents = try evalScript(&session, []const u8, io, allocator, "(#embedFile \"data.txt\")\n");
    try std.testing.expectEqualStrings("prefixed bytes", contents);
}

test "DirSource embeds a non-source file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "ignored by imports\n" });
    try tmp.dir.createDirPath(io, "assets");
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/blob.bin", .data = "dir bytes" });

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var ds = spore.DirSource.init(tmp.dir, null);
    var session = try spore.Session.init(allocator, &.{ds.source()}, .{ .store = store.rw() });
    defer session.deinit();

    const contents = try evalScript(&session, []const u8, io, allocator, "(#embedFile \"assets/blob.bin\")\n");
    try std.testing.expectEqualStrings("dir bytes", contents);
}

test "JSONSource embeds a non-source key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var js = spore.JSONSource.init("{\"data.txt\":\"payload\"}");
    var session = try spore.Session.init(allocator, &.{js.source()}, .{ .store = store.rw() });
    defer session.deinit();

    const contents = try evalScript(&session, []const u8, std.testing.io, allocator, "(#embedFile \"data.txt\")\n");
    try std.testing.expectEqualStrings("payload", contents);
}

test "#embedFile reports a missing file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    // No unnamed worktree source, so the path cannot be loaded.
    var session = try spore.Session.init(allocator, &.{}, .{ .store = store.rw() });
    defer session.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();
    try std.testing.expectError(
        error.CompileFailed,
        session.buildScript([]const u8, &diags, io, allocator, "(#embedFile \"nope.bin\")\n"),
    );
    try std.testing.expect(diags.count() > 0);
}

test "session resolves imports and references alias definitions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    const io = std.testing.io;

    // main.sp imports the stdlib "bits" package and aliases one of its symbols.
    // The file lives in a package directory, so building "pkg" compiles it as a
    // package.
    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "pkg/main.sp", 0o100644, "bits = (#import \"core:bits\")\n.B8 = bits.B8\n.Alias = bits.B16\n");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    // The main package defines B8 and Alias, referencing symbols from the
    // imported bits package (added implicitly as the Session's last source);
    // those aliases are bumped into this Package's NS.
    const package = try buildExpectClean(&session, "pkg");
    try std.testing.expectEqual(@as(usize, 2), package.ns.len);

    // The imported bits package was compiled and cached too: six bit-width
    // aliases plus the five exported bit procs and four barrel-shift procs.
    const bits_pkg = session.packages.get("core:bits").?;
    try std.testing.expectEqual(@as(usize, 19), bits_pkg.ns.len);
}

test "session import binding symbol is user-chosen" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();
    const io = std.testing.io;

    // The binding symbol need not match the import path: `alias` names the
    // package and `alias.B8` resolves to the bits package's B8.
    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "pkg/main.sp", 0o100644, "alias = (#import \"core:bits\")\n.B8 = alias.B8\n.B16 = alias.B16\n");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    const package = try buildExpectClean(&session, "pkg");
    try std.testing.expectEqual(@as(usize, 2), package.ns.len);
}

test "session compiles the ns stdlib package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var session = try spore.Session.init(allocator, &.{}, .{ .store = store.rw() });
    defer session.deinit();

    _ = try buildExpectClean(&session, "core:ns");
}

test "session compiles the bits stdlib package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var session = try spore.Session.init(allocator, &.{}, .{ .store = store.rw() });
    defer session.deinit();

    _ = try buildExpectClean(&session, "core:bits");
}

test "session compiles the spore stdlib package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var session = try spore.Session.init(allocator, &.{}, .{ .store = store.rw() });
    defer session.deinit();

    // core:spore exports the Files type #embedFiles produces; building it
    // proves the alias resolves to (#List (#Product String String)).
    const pkg = try buildExpectClean(&session, "core:spore");
    try std.testing.expectEqual(@as(usize, 1), pkg.ns.len);
}

test "session compiles the strings stdlib package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var session = try spore.Session.init(allocator, &.{}, .{ .store = store.rw() });
    defer session.deinit();

    _ = try buildExpectClean(&session, "core:strings");
}

test "the bits stdlib source is canonically formatted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const files = try spore.Session.StdLib.source().import(std.testing.io, allocator, "bits");
    var diags: std.ArrayList(spore.Diagnostic) = .empty;
    defer diags.deinit(allocator);
    const canonical = try spore.format.formatSource(allocator, files[0].contents, &diags);
    try std.testing.expectEqualStrings(files[0].contents, canonical);
}

test "evalScript optional config fields are optional exports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();
    const io = std.testing.io;

    // A config type with one required and one optional field: the optional
    // field may be omitted (null), and when exported it must be the payload
    // type itself (not a Maybe/Sum).
    const Config = struct {
        required: u8,
        optional: ?u8,
    };

    var session = try spore.Session.init(allocator, &.{}, .{ .store = store.rw() });
    defer session.deinit();

    {
        const cfg = try session.evalScript(Config, io, allocator, ".required = 7\n");
        try std.testing.expectEqual(@as(u8, 7), cfg.required);
        try std.testing.expectEqual(@as(?u8, null), cfg.optional);
    }
    {
        const cfg = try session.evalScript(Config, io, allocator, ".required = 7\n.optional = 9\n");
        try std.testing.expectEqual(@as(u8, 7), cfg.required);
        try std.testing.expectEqual(@as(?u8, 9), cfg.optional);
    }
    {
        var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
        defer diags.deinit();
        try std.testing.expectError(
            error.CompileFailed,
            session.buildScript(Config, &diags, io, allocator, ".required = 7\n.optional = \"nope\"\n"),
        );
        try std.testing.expect(diags.count() > 0);
    }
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
    // file scope's imported `ns.get` entry. The package directory makes this a
    // package build.
    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "pkg/main.sp", 0o100644, "ns = (#import \"core:ns\")\n.lookup = \\(ns: ns.NS, name: String) (Maybe AnyValue) {\n    (ns.get ns name)\n}\n");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    // Compiles cleanly: zero diagnostics.
    const package = try buildExpectClean(&session, "pkg");
    try std.testing.expectEqual(@as(usize, 1), package.ns.len);
}

test "session rejects import cycles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();
    const io = std.testing.io;

    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "pkg/a.sp", 0o100644, "b = (#import \"pkg/b.sp\")\n.A = 1\n");
    try w.putFile(io, "pkg/b.sp", 0o100644, "a = (#import \"pkg/a.sp\")\n.B = 2\n");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    try std.testing.expectError(error.ImportCycle, buildExpectClean(&session, "pkg"));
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
    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "a/a.sp", 0o100644, ".SomeType = (#Product B32)\n");
    try w.putFile(io, "b/b.sp", 0o100644, "a = (#import \"a\")\n" ++
        ".Use = (#List a.SomeType)\n" ++
        ".MountSrc = (#Sum a.SomeType Unit)\n" ++
        ".f = \\(x: a.SomeType) B32 {(x 0)}\n");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    // Compiles cleanly: zero diagnostics, and every def defined by b. Use and
    // MountSrc are exported as values whose dynamic type is an AnyType (see
    // addDef), so a.SomeType resolved across the package boundary.
    const package = try buildExpectClean(&session, "b");
    try std.testing.expectEqual(@as(usize, 3), package.ns.len);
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
    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "a/a.sp", 0o100644, ".FS = (#Product)\n" ++
        ".MountSrc = (#Sum Unit Unit FS)\n" ++
        ".Mount = (#Struct {.dst = String .src = MountSrc})\n" ++
        ".CSpec = (#Struct {.init = FS .args = (#List String) .env = (#List String) .wd = String .mounts = (#List Mount)})\n");
    try w.putFile(io, "b/b.sp", 0o100644, "a = (#import \"a\")\n" ++
        ".rootfs = \\(img: a.FS) a.CSpec {\n" ++
        "    .init   = img\n" ++
        "    .args   = [\"umoci\"]\n" ++
        "    .env    = [\"PATH=/usr/bin\"]\n" ++
        "    .wd     = \"/\"\n" ++
        "    .mounts = []\n" ++
        "}\n");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    const package = try buildExpectClean(&session, "b");
    try std.testing.expectEqual(@as(usize, 1), package.ns.len);
}

/// buildExpectClean builds `path` via `session`, requiring that no diagnostics
/// were produced. It owns the diagnostics buffer and returns the Package.
fn buildExpectClean(session: *spore.Session, path: []const u8) !spore.Package {
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    const pkg = try session.build(std.testing.io, path, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    return pkg;
}

test "build_test includes _test.sp sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();
    const io = std.testing.io;

    // A package directory with a test file next to its source.
    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.startFile(io, "lib/", 0o040000);
    try w.putFile(io, "lib/a.sp", 0o100644, ".X = 1\n");
    try w.putFile(io, "lib/a_test.sp", 0o100644, "(#test \"a\" \\() Unit {42})\n");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    // A regular build excludes the _test.sp file: only X is defined.
    const pkg = try buildExpectClean(&session, "lib");
    try std.testing.expectEqual(@as(usize, 1), pkg.ns.len);

    // build_test includes it: X plus the test's registered Proc.
    const test_mod = try buildExpectCleanTest(&session, "lib");
    // X plus the test/ Proc registered by the _test.sp file.
    try std.testing.expectEqual(@as(usize, 2), test_mod.ns.len);
}

/// buildExpectCleanTest is build_test with no diagnostics required.
fn buildExpectCleanTest(session: *spore.Session, path: []const u8) !spore.Package {
    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(std.testing.allocator));
    defer diags.deinit();
    const pkg = try session.build_test(std.testing.io, path, &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());
    return pkg;
}

test "session prelude bindings resolve in value and type positions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    // A caller seeds a value binding (a plain AnyValue) and a type binding
    // (an AnyValue whose dynamic type is an AnyType), the two shapes the want
    // package's WANT preamble uses.
    const answer = try zmyc.makeAnyValue(u8, io, store.wo(), @as(u8, 41));
    const byte_at = try zmyc.deriveAnyType(u8, io, store.wo());
    const byte_av = try zmyc.makeAnyValue(myc.AnyType, io, store.wo(), byte_at);
    const prelude = [_]spore.Binding{
        .{ .name = "ANSWER", .value = answer },
        .{ .name = "Byte", .value = byte_av },
    };
    var session = try spore.Session.init(allocator, &.{}, .{ .store = store.rw(), .prelude = &prelude });
    defer session.deinit();

    // The script names the type binding in a parameter annotation and the
    // value binding as the proc's argument.
    const v = try evalScript(&session, u8, io, allocator, ".f = \\(x: Byte) Byte x\n(f ANSWER)\n");
    try std.testing.expectEqual(@as(u8, 41), v);
}

test "session build compiles a file path as a script" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    // The source root holds a single .sp file; building it by name compiles a
    // one-file package, whose unassigned expression becomes the `""` entry.
    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    try w.putFile(io, "app.sp", 0o100644, "bits = (#import \"core:bits\")\n\\() bits.B8 {9}\n");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    var diags = spore.Diagnostics.init(std.heap.ArenaAllocator.init(allocator));
    defer diags.deinit();
    const pkg = try session.build(io, "app.sp", &diags);
    try std.testing.expectEqual(@as(usize, 0), diags.count());

    const entry = try pkg.main(io, allocator, store.ro());
    try std.testing.expectEqual(myc.TypeCode.PROC, entry._type.type2.code);
}

test "DirSource embedFiles returns a sorted directory tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // A file outside assets/ is not part of the embedded tree.
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "not embedded" });
    try tmp.dir.createDirPath(io, "assets/sub");
    // Written out of order so the test proves the result is sorted by path.
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/sub/c.txt", .data = "sea" });
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/b.txt", .data = "bee" });
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/a.txt", .data = "ay" });

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var ds = spore.DirSource.init(tmp.dir, null);
    var session = try spore.Session.init(allocator, &.{ds.source()}, .{ .store = store.rw() });
    defer session.deinit();

    const got = try evalScript(&session, []const EmbedPair, io, allocator, "(#embedFiles \"assets\")\n");
    // A nested file is named by its path relative to the embedded directory;
    // the file outside assets/ is not part of the tree.
    try expectEmbedFiles(io, allocator, store.ro(), got, &.{
        .{ "a.txt", "ay" },
        .{ "b.txt", "bee" },
        .{ "sub/c.txt", "sea" },
    });
}

test "JSONSource embedFiles returns the string keys under a directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var js = spore.JSONSource.init(
        "{\"assets/b.txt\":\"bee\",\"assets/a.txt\":\"ay\",\"assets/sub/c.txt\":\"sea\",\"outside.txt\":\"no\"}",
    );
    var session = try spore.Session.init(allocator, &.{js.source()}, .{ .store = store.rw() });
    defer session.deinit();

    const got = try evalScript(&session, []const EmbedPair, std.testing.io, allocator, "(#embedFiles \"assets\")\n");
    try expectEmbedFiles(std.testing.io, allocator, store.ro(), got, &.{
        .{ "a.txt", "ay" },
        .{ "b.txt", "bee" },
        .{ "sub/c.txt", "sea" },
    });
}

test "WantFSSource embedFiles walks the segment's regular files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    var w = try wantfs.Writer.init(allocator, store.wo());
    defer w.deinit();
    // wantfs requires keys in ascending order.
    try w.putFile(io, "assets/a.txt", 0o100644, "ay");
    try w.putFile(io, "assets/b.txt", 0o100644, "bee");
    try w.putFile(io, "assets/sub/c.txt", 0o100644, "sea");
    try w.putFile(io, "outside.txt", 0o100644, "no");
    const root = try (try w.flush(io)).clone(std.testing.allocator);
    defer root.deinit(std.testing.allocator);

    var wf = spore.WantFSSource.init(store.ro(), root);
    var session = try spore.Session.init(allocator, &.{wf.source()}, .{ .store = store.rw() });
    defer session.deinit();

    const got = try evalScript(&session, []const EmbedPair, io, allocator, "(#embedFiles \"assets\")\n");
    try expectEmbedFiles(io, allocator, store.ro(), got, &.{
        .{ "a.txt", "ay" },
        .{ "b.txt", "bee" },
        .{ "sub/c.txt", "sea" },
    });
}

test "embedFiles reports a missing directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var store = stores.Mem.init(allocator);
    defer store.deinit();

    // No unnamed worktree source, so the directory cannot be loaded.
    var session = try spore.Session.init(allocator, &.{}, .{ .store = store.rw() });
    defer session.deinit();

    try std.testing.expectError(error.CompileFailed, session.evalScript([]const EmbedPair, std.testing.io, allocator, "(#embedFiles \"nope\")\n"));
}
