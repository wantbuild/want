//! stdlib_source is the embedded want standard library as a Spore Source. It
//! serves the JSON-packed `.sp`/Zig/linker sources plus the prebuilt linuxemu
//! ELF at `os/dnu/linuxemu/linuxemu-amd64`, which is exposed only to `#embedFile`
//! (not to directory listings, so `#embedFiles "want:os/dnu"` stays source-only).

const std = @import("std");
const spore = @import("spore");
const embedded = @import("stdlib");

const JSON = spore.JSONSource.init(embedded.json);
const JSON_SRC = JSON.source();
var marker: u8 = 0;

/// data is the embedded stdlib JSON map.
pub const data = embedded.json;
/// extra_path is the guest-runner ELF's path inside the embedded tree.
pub const extra_path = "os/dnu/linuxemu/linuxemu-amd64";
/// extra_data is the prebuilt amd64 linuxemu ELF.
pub const extra_data = embedded.linuxemu_amd64;

/// source returns the combined Spore Source.
pub fn source() spore.Source {
    return .{
        .data = @ptrCast(&marker),
        .func = importFn,
        .is_file = isFileFn,
        .read_file = readFileFn,
        .read_dir = readDirFn,
    };
}

fn importFn(ud: ?*anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!spore.FileSlice {
    _ = ud;
    return JSON_SRC.import(io, alloc, path);
}

fn isFileFn(ud: ?*anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!bool {
    _ = ud;
    if (std.mem.eql(u8, path, extra_path)) return true;
    return JSON_SRC.isFile(io, alloc, path);
}

fn readFileFn(ud: ?*anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror![]u8 {
    _ = ud;
    if (std.mem.eql(u8, path, extra_path)) return alloc.dupe(u8, extra_data);
    return JSON_SRC.readFile(io, alloc, path);
}

fn readDirFn(ud: ?*anyopaque, io: std.Io, alloc: std.mem.Allocator, path: []const u8) anyerror!spore.FileSlice {
    _ = ud;
    return JSON_SRC.readDir(io, alloc, path);
}
