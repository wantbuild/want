//! gen.zig builds the wantbuild.io website from the example module's sources.
//! It reads example/catalog.json (one entry per example: name, title,
//! summary, tags), walks each named example directory, and inlines every file
//! into one data script so the finished site is a handful of static files with
//! no server-side component. style.css and app.js are copied through
//! unchanged; index.html gets its data marker replaced.
//!
//! Usage: gen <www-dir> <example-dir> <out-dir>
//!
//! The build runs this from build/www.want inside the pinned Zig container
//! (see that file), with the module's www/ and example/ trees mounted.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// max_file_bytes caps any single source file the generator reads. Example
/// files are source code; anything bigger is a mistake.
const max_file_bytes = 1 << 22;

/// marker is the placeholder in www/index.html that the data script replaces.
const marker = "<!--WANT:EXAMPLES-->";

/// CatalogEntry is one row of example/catalog.json: the metadata shown in the
/// site's cards. `name` names the example directory.
const CatalogEntry = struct {
    name: []const u8,
    title: []const u8,
    summary: []const u8,
    tags: []const []const u8,
};

/// FileEntry is one source file of an example, path relative to the example
/// directory.
const FileEntry = struct {
    path: []const u8,
    content: []const u8,
};

/// ExampleOut is one example as the data script carries it.
const ExampleOut = struct {
    name: []const u8,
    title: []const u8,
    summary: []const u8,
    tags: []const []const u8,
    files: []const FileEntry,
};

/// SiteData is the object window.WANT_EXAMPLES is set to.
const SiteData = struct {
    examples: []const ExampleOut,
};

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(alloc);
    defer alloc.free(args);
    if (args.len != 4) {
        std.debug.print("usage: {s} <www-dir> <example-dir> <out-dir>\n", .{args[0]});
        std.process.exit(2);
    }
    const www_path = args[1];
    const example_path = args[2];
    const out_path = args[3];

    // The generator's allocations are released when it exits; an arena keeps
    // the code free of per-allocation ownership.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cwd = Io.Dir.cwd();
    var www = try cwd.openDir(io, www_path, .{ .iterate = true });
    defer www.close(io);
    var ex = try cwd.openDir(io, example_path, .{ .iterate = true });
    defer ex.close(io);
    var out = try cwd.openDir(io, out_path, .{ .iterate = true });
    defer out.close(io);

    // The catalog is the site's source of truth for which examples exist and
    // how they are described.
    const catalog_bytes = try ex.readFileAlloc(io, "catalog.json", arena, .limited(max_file_bytes));
    const catalog = try std.json.parseFromSliceLeaky([]const CatalogEntry, arena, catalog_bytes, .{});
    if (catalog.len == 0) return error.EmptyCatalog;

    // Every direct subdirectory of the example module must be a catalog
    // entry, so a new example directory cannot silently miss the site.
    var dirs = ex.iterate();
    while (try dirs.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (findCatalog(catalog, entry.name) == null) {
            std.debug.print("gen: example directory \"{s}\" is not in catalog.json\n", .{entry.name});
            return error.UncataloguedExample;
        }
    }

    const examples = try arena.alloc(ExampleOut, catalog.len);
    for (catalog, 0..) |entry, i| {
        for (catalog[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, entry.name)) {
                std.debug.print("gen: catalog.json names \"{s}\" twice\n", .{entry.name});
                return error.DuplicateCatalogEntry;
            }
        }
        examples[i] = try collectExample(io, ex, arena, entry);
    }

    // Serialize the site data. `<` is escaped as \u003c so file contents can
    // never close the surrounding <script> element.
    var json_buf = Io.Writer.Allocating.init(arena);
    try std.json.Stringify.value(SiteData{ .examples = examples }, .{}, &json_buf.writer);
    var escaped_buf = Io.Writer.Allocating.init(arena);
    for (json_buf.written()) |byte| {
        if (byte == '<') {
            try escaped_buf.writer.writeAll("\\u003c");
        } else {
            try escaped_buf.writer.writeByte(byte);
        }
    }

    // Splice the data script into the page template.
    const template = try www.readFileAlloc(io, "index.html", arena, .limited(max_file_bytes));
    const at = std.mem.indexOf(u8, template, marker) orelse {
        std.debug.print("gen: index.html does not contain {s}\n", .{marker});
        return error.MissingMarker;
    };
    var html_buf = Io.Writer.Allocating.init(arena);
    try html_buf.writer.writeAll(template[0..at]);
    try html_buf.writer.writeAll("<script>window.WANT_EXAMPLES = ");
    try html_buf.writer.writeAll(escaped_buf.written());
    try html_buf.writer.writeAll(";</script>");
    try html_buf.writer.writeAll(template[at + marker.len ..]);
    try out.writeFile(io, .{ .sub_path = "index.html", .data = html_buf.written() });

    // The stylesheet and script are static assets; copy them through.
    for ([_][]const u8{ "style.css", "app.js" }) |name| {
        const data = try www.readFileAlloc(io, name, arena, .limited(max_file_bytes));
        try out.writeFile(io, .{ .sub_path = name, .data = data });
    }
}

/// collectExample walks one catalogued example directory and returns its
/// entry with every source file read. The build outputs (the unit target's
/// "build" path) are skipped: the site shows the files a developer writes,
/// not what the build produces from them.
fn collectExample(io: Io, ex: Io.Dir, arena: Allocator, entry: CatalogEntry) !ExampleOut {
    var dir = ex.openDir(io, entry.name, .{ .iterate = true }) catch |err| {
        std.debug.print("gen: catalog entry \"{s}\" has no directory: {s}\n", .{ entry.name, @errorName(err) });
        return err;
    };
    defer dir.close(io);

    var files = std.array_list.Managed(FileEntry).init(arena);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |walk_entry| {
        if (walk_entry.kind != .file) continue;
        const path = walk_entry.path;
        if (isBuildOutput(path)) continue;
        const content = try dir.readFileAlloc(io, path, arena, .limited(max_file_bytes));
        if (!std.unicode.utf8ValidateSlice(content)) {
            std.debug.print("gen: {s}/{s} is not valid UTF-8\n", .{ entry.name, path });
            return error.NotUtf8;
        }
        try files.append(.{ .path = try arena.dupe(u8, path), .content = content });
    }
    std.mem.sort(FileEntry, files.items, {}, lessByPath);

    return .{
        .name = entry.name,
        .title = entry.title,
        .summary = entry.summary,
        .tags = entry.tags,
        .files = try files.toOwnedSlice(),
    };
}

/// isBuildOutput reports whether a path inside an example directory is a build
/// output rather than a source: the "build" entry the unit target's derived
/// output name produces (or anything beneath it), and the protoc-generated Go
/// code the protobuf example's .wants target declares as its outputs.
fn isBuildOutput(path: []const u8) bool {
    if (std.mem.eql(u8, path, "build")) return true;
    if (std.mem.startsWith(u8, path, "build/")) return true;
    if (std.mem.endsWith(u8, path, ".pb.go")) return true;
    return std.mem.endsWith(u8, path, ".twirp.go");
}

/// findCatalog returns the catalog entry named `name`, or null.
fn findCatalog(catalog: []const CatalogEntry, name: []const u8) ?CatalogEntry {
    for (catalog) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

/// lessByPath orders file entries by path, so the site's trees are stable.
fn lessByPath(_: void, a: FileEntry, b: FileEntry) bool {
    return std.mem.lessThan(u8, a.path, b.path);
}
