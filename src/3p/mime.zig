//! mime.zig maps file paths to the MIME types HTTP uploads carry. It is
//! shared by the third-party upload clients that send files with a content
//! type (the Cloudflare Pages deploy and the GitHub release upload); it knows
//! nothing about either API.
const std = @import("std");

/// contentTypeFor maps an asset path's extension to the MIME type its upload
/// carries. Unknown extensions fall back to application/octet-stream.
pub fn contentTypeFor(path: []const u8) []const u8 {
    const ext = extensionOf(path);
    if (ext.len == 0) return "application/octet-stream";
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "html", "text/html" },
        .{ "htm", "text/html" },
        .{ "css", "text/css" },
        .{ "js", "text/javascript" },
        .{ "mjs", "text/javascript" },
        .{ "cjs", "text/javascript" },
        .{ "json", "application/json" },
        .{ "map", "application/json" },
        .{ "txt", "text/plain" },
        .{ "md", "text/markdown" },
        .{ "csv", "text/csv" },
        .{ "xml", "application/xml" },
        .{ "yaml", "application/yaml" },
        .{ "yml", "application/yaml" },
        .{ "toml", "application/toml" },
        .{ "svg", "image/svg+xml" },
        .{ "png", "image/png" },
        .{ "jpg", "image/jpeg" },
        .{ "jpeg", "image/jpeg" },
        .{ "gif", "image/gif" },
        .{ "webp", "image/webp" },
        .{ "avif", "image/avif" },
        .{ "ico", "image/x-icon" },
        .{ "bmp", "image/bmp" },
        .{ "tif", "image/tiff" },
        .{ "tiff", "image/tiff" },
        .{ "woff", "font/woff" },
        .{ "woff2", "font/woff2" },
        .{ "ttf", "font/ttf" },
        .{ "otf", "font/otf" },
        .{ "eot", "application/vnd.ms-fontobject" },
        .{ "wasm", "application/wasm" },
        .{ "pdf", "application/pdf" },
        .{ "mp3", "audio/mpeg" },
        .{ "mp4", "video/mp4" },
        .{ "webm", "video/webm" },
        .{ "ogg", "audio/ogg" },
        .{ "ogv", "video/ogg" },
        .{ "wav", "audio/wav" },
        .{ "flac", "audio/flac" },
        .{ "vtt", "text/vtt" },
        .{ "webmanifest", "application/manifest+json" },
        .{ "zip", "application/zip" },
        .{ "gz", "application/gzip" },
        .{ "tar", "application/x-tar" },
        .{ "atom", "application/atom+xml" },
        .{ "rss", "application/rss+xml" },
    });
    return map.get(ext) orelse "application/octet-stream";
}

/// extensionOf returns a file path's extension without the dot, as Node's
/// path.extname does: the segment after the last dot of the basename, or ""
/// when there is none (dotfiles and trailing dots included).
pub fn extensionOf(path: []const u8) []const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return "";
    if (dot == 0 or dot + 1 == base.len) return "";
    return base[dot + 1 ..];
}
