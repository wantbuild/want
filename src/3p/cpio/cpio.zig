//! The `newc` (SVR4) CPIO format: encoder and decoder.
//!
//! This is the format Linux uses for `initramfs` images.  A kernel
//! `initramfs` is one or more `newc` archives concatenated together; the
//! kernel unpacks them in order, later entries overwriting earlier ones.
//! The format is uncompressed by default, though a single gzip/xz/zstd layer
//! is allowed: the kernel decompresses the whole image before unpacking.
//!
//! The codec here is deliberately standalone (std only): the want executor
//! uses it to serialize a `wantfs` tree into a bootable image, and the vm
//! executor's guest code uses it to read one.  It never touches the host
//! filesystem and has no process dependency on `cpio(1)`.
//!
//! ## Entry layout
//!
//! Every entry is an ASCII header, a NUL-terminated name, and the file data:
//!
//!     "070701" + 13 eight-digit hex fields (104 bytes)  = 110-byte header
//!     name bytes, including the trailing NUL
//!     zero padding to a 4-byte boundary (relative to the archive start)
//!     file data bytes
//!     zero padding to a 4-byte boundary (relative to the archive start)
//!
//! The 13 fields, in order, are: inode, mode, uid, gid, nlink, mtime, file
//! size, device major, device minor, rdev major, rdev minor, name size
//! (including the NUL), and a checksum (always zero for `070701`; the
//! `070702` variant sums the data bytes).  The archive ends with an entry
//! named `TRAILER!!!`, after which the image is zero-padded to a 512-byte
//! boundary.

const std = @import("std");

/// Magic identifying a `newc` archive.
pub const magic = "070701";

/// Magic identifying the checksummed variant.
pub const magic_crc = "070702";

/// Bytes in an entry header: the 6-byte magic plus 13 eight-digit fields.
pub const header_size = 110;

/// Entries and their data are padded to this boundary.
pub const align_size = 4;

/// The whole archive is padded to this boundary.
pub const block_size = 512;

/// The name of the final entry.
pub const trailer = "TRAILER!!!";

/// The kind of object an entry describes.
pub const Kind = enum {
    file,
    directory,
    symlink,
    char_device,
    block_device,
    fifo,
    socket,
};

/// POSIX file-type bits, as they appear in the header `mode` field.  These
/// are stable across architectures and independent of the host libc.
pub const file_type = struct {
    pub const mask: u32 = 0o170000;
    pub const file: u32 = 0o100000;
    pub const directory: u32 = 0o040000;
    pub const symlink: u32 = 0o120000;
    pub const char_device: u32 = 0o020000;
    pub const block_device: u32 = 0o060000;
    pub const fifo: u32 = 0o010000;
    pub const socket: u32 = 0o140000;
};

/// The file-type bits for `kind`.
pub fn typeBits(kind: Kind) u32 {
    return switch (kind) {
        .file => file_type.file,
        .directory => file_type.directory,
        .symlink => file_type.symlink,
        .char_device => file_type.char_device,
        .block_device => file_type.block_device,
        .fifo => file_type.fifo,
        .socket => file_type.socket,
    };
}

/// The header `mode` for `kind` with the given permission bits.
pub fn encodeMode(kind: Kind, perms: u32) u32 {
    return typeBits(kind) | (perms & 0o7777);
}

/// The permission bits from a header `mode`.
pub fn decodePerms(mode: u32) u32 {
    return mode & 0o7777;
}

/// The kind named by a header `mode`.
pub fn kindOf(mode: u32) error{UnknownFileType}!Kind {
    return switch (mode & file_type.mask) {
        file_type.file => .file,
        file_type.directory => .directory,
        file_type.symlink => .symlink,
        file_type.char_device => .char_device,
        file_type.block_device => .block_device,
        file_type.fifo => .fifo,
        file_type.socket => .socket,
        else => error.UnknownFileType,
    };
}

/// One archive entry.  `data` holds file contents for a regular file and the
/// link target for a symlink; it is empty for every other kind.
pub const Entry = struct {
    /// Path inside the archive, relative and without a leading `/`.
    name: []const u8,
    kind: Kind,
    /// Permission bits; the file-type bits are added on encode and stripped
    /// on decode.
    perms: u32 = 0o644,
    uid: u32 = 0,
    gid: u32 = 0,
    mtime: u32 = 0,
    /// Link count.  Zero means "choose a sensible default": 2 for a
    /// directory, 1 otherwise.
    nlink: u32 = 0,
    rdev_major: u32 = 0,
    rdev_minor: u32 = 0,
    data: []const u8 = "",
};

/// Encodes entries into a `newc` archive.
pub const Encoder = struct {
    out: *std.Io.Writer,
    /// Next inode number to assign.
    ino: u32 = 1,
    /// Bytes written so far, tracked so that padding can be computed even
    /// when `out` buffers or flushes internally.
    written: u64 = 0,
    finished: bool = false,

    pub const Error = std.Io.Writer.Error || error{
        FileTooLarge,
        MissingName,
        NameTooLong,
    };

    pub fn init(out: *std.Io.Writer) Encoder {
        return .{ .out = out };
    }

    /// Writes one entry.  Entries are emitted in call order; callers must
    /// add a directory before anything inside it.
    pub fn add(self: *Encoder, entry: Entry) Error!void {
        return self.addWithMode(entry, encodeMode(entry.kind, entry.perms));
    }

    fn addWithMode(self: *Encoder, entry: Entry, mode: u32) Error!void {
        std.debug.assert(!self.finished);
        if (entry.name.len == 0) return error.MissingName;
        if (entry.name.len >= std.math.maxInt(u32)) return error.NameTooLong;
        if (entry.data.len > std.math.maxInt(u32)) return error.FileTooLarge;

        const nlink: u32 = if (entry.nlink != 0)
            entry.nlink
        else if (entry.kind == .directory)
            2
        else
            1;

        try self.writeAll(magic);
        try self.writeHex(self.ino);
        self.ino +%= 1;
        try self.writeHex(mode);
        try self.writeHex(entry.uid);
        try self.writeHex(entry.gid);
        try self.writeHex(nlink);
        try self.writeHex(entry.mtime);
        try self.writeHex(@intCast(entry.data.len));
        // Source device numbers are always zero for an initramfs.
        try self.writeHex(0);
        try self.writeHex(0);
        try self.writeHex(entry.rdev_major);
        try self.writeHex(entry.rdev_minor);
        try self.writeHex(@intCast(entry.name.len + 1));
        try self.writeHex(0);

        try self.writeAll(entry.name);
        try self.writeByte(0);
        try self.padTo(align_size);

        try self.writeAll(entry.data);
        try self.padTo(align_size);
    }

    /// Convenience wrapper for a regular file.
    pub fn addFile(self: *Encoder, name: []const u8, data: []const u8, perms: u32) Error!void {
        return self.add(.{ .name = name, .kind = .file, .perms = perms, .data = data });
    }

    /// Convenience wrapper for a directory.
    pub fn addDirectory(self: *Encoder, name: []const u8, perms: u32) Error!void {
        return self.add(.{ .name = name, .kind = .directory, .perms = perms });
    }

    /// Convenience wrapper for a symlink.
    pub fn addSymlink(self: *Encoder, name: []const u8, target: []const u8) Error!void {
        return self.add(.{ .name = name, .kind = .symlink, .perms = 0o777, .data = target });
    }

    /// Convenience wrapper for a character device.
    pub fn addCharDevice(self: *Encoder, name: []const u8, perms: u32, major: u32, minor: u32) Error!void {
        return self.add(.{
            .name = name,
            .kind = .char_device,
            .perms = perms,
            .rdev_major = major,
            .rdev_minor = minor,
        });
    }

    /// Writes the `TRAILER!!!` entry and pads the archive to a 512-byte
    /// boundary.  No further entries may be added afterwards.
    pub fn finish(self: *Encoder) Error!void {
        std.debug.assert(!self.finished);
        // The trailer's mode is zero, not the regular-file type bits that
        // `add` would derive from `kind`.
        try self.addWithMode(.{ .name = trailer, .kind = .file, .perms = 0, .nlink = 1 }, 0);
        try self.padTo(block_size);
        self.finished = true;
    }

    fn writeHex(self: *Encoder, value: u32) Error!void {
        var buf: [8]u8 = undefined;
        var v = value;
        var i: usize = buf.len;
        const digits = "0123456789ABCDEF";
        while (i > 0) {
            i -= 1;
            buf[i] = digits[v & 0xF];
            v >>= 4;
        }
        try self.writeAll(&buf);
    }

    fn writeAll(self: *Encoder, bytes: []const u8) Error!void {
        try self.out.writeAll(bytes);
        self.written += bytes.len;
    }

    fn writeByte(self: *Encoder, byte: u8) Error!void {
        try self.out.writeByte(byte);
        self.written += 1;
    }

    fn padTo(self: *Encoder, comptime boundary: u64) Error!void {
        const aligned = std.mem.alignForward(u64, self.written, boundary);
        const pad = aligned - self.written;
        try self.out.splatByteAll(0, pad);
        self.written += pad;
    }
};

/// Walks the entries of a `newc` archive.
///
/// The backing bytes must outlive the returned entries, which are slices into
/// them.
pub const Decoder = struct {
    bytes: []const u8,
    pos: usize = 0,
    done: bool = false,

    pub const Error = error{
        BadMagic,
        Truncated,
        InvalidHeader,
        UnknownFileType,
        MissingTrailer,
    };

    pub fn init(bytes: []const u8) Decoder {
        return .{ .bytes = bytes };
    }

    /// Returns the next entry, or null after the last trailer.  Returns an
    /// error for malformed input.
    ///
    /// An initramfs concatenates several `newc` archives; each ends with its
    /// own trailer.  The decoder walks across them so callers see one flat
    /// stream of entries, ignoring the zero padding between archives.  Entries
    /// from a later archive therefore follow earlier ones, matching how the
    /// kernel overrides earlier files with later ones of the same name.
    pub fn next(self: *Decoder) Error!?Entry {
        while (true) {
            if (self.done) return null;
            if (self.pos + header_size > self.bytes.len) return error.Truncated;

            const header = self.bytes[self.pos..][0..header_size];
            if (!std.mem.eql(u8, header[0..6], magic) and
                !std.mem.eql(u8, header[0..6], magic_crc))
            {
                return error.BadMagic;
            }

            var fields: [13]u32 = undefined;
            for (&fields, 0..) |*field, i| {
                field.* = std.fmt.parseInt(u32, header[6 + i * 8 ..][0..8], 16) catch
                    return error.InvalidHeader;
            }
            // fields[6] is the file size, fields[11] the name size.
            const data_size = fields[6];
            const name_size = fields[11];
            if (name_size == 0) return error.InvalidHeader;

            const name_start = self.pos + header_size;
            if (name_start + name_size > self.bytes.len) return error.Truncated;
            const name_with_nul = self.bytes[name_start..][0..name_size];
            if (name_with_nul[name_size - 1] != 0) return error.InvalidHeader;
            const name = name_with_nul[0 .. name_size - 1];

            const data_start = std.mem.alignForward(usize, name_start + name_size, align_size);
            if (data_start + data_size > self.bytes.len) return error.Truncated;
            const data = self.bytes[data_start..][0..data_size];
            self.pos = std.mem.alignForward(usize, data_start + data_size, align_size);

            if (std.mem.eql(u8, name, trailer)) {
                // Skip the zero padding after the trailer and resume at the
                // next archive if one follows; otherwise stop.
                var next_pos = self.pos;
                while (next_pos < self.bytes.len and self.bytes[next_pos] == 0) next_pos += 1;
                if (next_pos + 6 <= self.bytes.len and
                    (std.mem.eql(u8, self.bytes[next_pos..][0..6], magic) or
                        std.mem.eql(u8, self.bytes[next_pos..][0..6], magic_crc)))
                {
                    self.pos = std.mem.alignForward(usize, next_pos, align_size);
                    continue;
                }
                self.done = true;
                return null;
            }

            const kind = kindOf(fields[1]) catch return error.UnknownFileType;
            return .{
                .name = name,
                .kind = kind,
                .perms = decodePerms(fields[1]),
                .uid = fields[2],
                .gid = fields[3],
                .nlink = fields[4],
                .mtime = fields[5],
                .rdev_major = fields[9],
                .rdev_minor = fields[10],
                .data = data,
            };
        }
    }
};

const testing = std.testing;

fn encodeAll(allocator: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var encoder = Encoder.init(&out.writer);
    for (entries) |entry| try encoder.add(entry);
    try encoder.finish();
    return allocator.dupe(u8, out.written());
}

test "exact framing of a single file" {
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var encoder = Encoder.init(&writer);
    try encoder.addFile("a", "hi", 0o644);
    try encoder.finish();

    const out = writer.buffered();
    try testing.expectEqual(@as(usize, block_size), out.len);

    // Header (110) + "a\0" (2) + "hi" (2) + 2 padding bytes.
    const expect_prefix = "070701" ++
        "00000001" ++ // ino
        "000081A4" ++ // mode: regular | 0644
        "00000000" ++ // uid
        "00000000" ++ // gid
        "00000001" ++ // nlink
        "00000000" ++ // mtime
        "00000002" ++ // file size
        "00000000" ++ // dev major
        "00000000" ++ // dev minor
        "00000000" ++ // rdev major
        "00000000" ++ // rdev minor
        "00000002" ++ // name size
        "00000000" ++ // checksum
        "a\x00" ++
        "hi\x00\x00";
    try testing.expectEqualStrings(expect_prefix, out[0..expect_prefix.len]);

    // The trailer follows the file entry.  Its name is "TRAILER!!!" (10
    // bytes) plus the NUL in the name size (11), then zero padding, and the
    // archive is zero-filled out to 512 bytes.
    try testing.expectEqualStrings(
        "070701" ++
            "00000002" ++
            "00000000" ++ // trailer mode is zero
            "00000000" ++
            "00000000" ++
            "00000001" ++
            "00000000" ++
            "00000000" ++
            "00000000" ++
            "00000000" ++
            "00000000" ++
            "00000000" ++
            "0000000B" ++ // "TRAILER!!!" + NUL
            "00000000" ++
            "TRAILER!!!\x00" ++
            "\x00\x00\x00",
        out[116..240],
    );
    for (out[240..]) |b| try testing.expectEqual(@as(u8, 0), b);
}

test "round trip preserves entries and order" {
    const entries = [_]Entry{
        .{ .name = "bin", .kind = .directory, .perms = 0o755 },
        .{ .name = "bin/sh", .kind = .symlink, .data = "busybox" },
        .{ .name = "etc", .kind = .directory, .perms = 0o755 },
        .{ .name = "etc/hostname", .kind = .file, .perms = 0o644, .data = "box\n" },
        .{ .name = "init", .kind = .file, .perms = 0o755, .data = "#!/bin/sh\n" },
        .{ .name = "dev/console", .kind = .char_device, .perms = 0o600, .rdev_major = 5, .rdev_minor = 1 },
        .{ .name = "lib/modules/x.ko", .kind = .file, .perms = 0o644, .data = "\x00\x01\x02\x03" },
    };

    const bytes = try encodeAll(testing.allocator, &entries);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(usize, 0), bytes.len % block_size);

    var decoder = Decoder.init(bytes);
    var i: usize = 0;
    while (try decoder.next()) |got| : (i += 1) {
        try testing.expect(i < entries.len);
        const want = entries[i];
        try testing.expectEqualStrings(want.name, got.name);
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqual(want.perms, got.perms);
        try testing.expectEqual(want.rdev_major, got.rdev_major);
        try testing.expectEqual(want.rdev_minor, got.rdev_minor);
        try testing.expectEqualStrings(want.data, got.data);
    }
    try testing.expectEqual(entries.len, i);
}

test "alignment holds for every name and data remainder" {
    // Exercise every combination of name and data length modulo 4, since the
    // padding is what most often gets the format wrong.
    for (0..4) |name_extra| {
        for (0..4) |data_extra| {
            var name_buf: [8]u8 = undefined;
            name_buf[0] = 'f';
            for (name_buf[1 .. 2 + name_extra]) |*b| b.* = 'x';
            const name = name_buf[0 .. 1 + name_extra];

            var data_buf: [4]u8 = undefined;
            const data = data_buf[0..data_extra];
            @memset(data, 'd');

            var out: std.Io.Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            var encoder = Encoder.init(&out.writer);
            try encoder.addFile(name, data, 0o644);
            try encoder.finish();

            var decoder = Decoder.init(out.written());
            const got = (try decoder.next()) orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(name, got.name);
            try testing.expectEqualStrings(data, got.data);
            try testing.expect((try decoder.next()) == null);
        }
    }
}

test "decoder reads a hand-written archive" {
    // One directory and one file, hand-framed to prove the decoder does not
    // depend on our encoder's quirks.
    const raw =
        "070701" ++
        "00000007" ++ // ino
        "000041ED" ++ // directory | 0755
        "00000000" ++ "00000000" ++
        "00000002" ++ // nlink
        "00000000" ++
        "00000000" ++ // file size
        "00000000" ++ "00000000" ++ "00000000" ++ "00000000" ++
        "00000004" ++ // name size: "etc\0"
        "00000000" ++
        "etc\x00\x00\x00" ++ // name, padded to 4
        "070701" ++
        "00000008" ++ // ino
        "000081A4" ++ // regular | 0644
        "00000000" ++ "00000000" ++
        "00000001" ++
        "00000000" ++
        "00000003" ++ // file size
        "00000000" ++ "00000000" ++ "00000000" ++ "00000000" ++
        "00000006" ++ // name size: "etc/a\0"
        "00000000" ++
        "etc/a\x00" ++ // name, already 4-aligned
        "hey\x00" ++ // data, padded to 4

        "070701" ++
        "00000009" ++
        "00000000" ++
        "00000000" ++ "00000000" ++
        "00000001" ++
        "00000000" ++
        "00000000" ++
        "00000000" ++ "00000000" ++ "00000000" ++ "00000000" ++
        "0000000B" ++
        "00000000" ++
        "TRAILER!!!\x00\x00\x00\x00";

    var decoder = Decoder.init(raw);
    const dir = (try decoder.next()) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("etc", dir.name);
    try testing.expectEqual(Kind.directory, dir.kind);
    try testing.expectEqual(@as(u32, 0o755), dir.perms);
    try testing.expectEqual(@as(u32, 2), dir.nlink);

    const file = (try decoder.next()) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("etc/a", file.name);
    try testing.expectEqual(Kind.file, file.kind);
    try testing.expectEqualStrings("hey", file.data);

    try testing.expect((try decoder.next()) == null);
    try testing.expect((try decoder.next()) == null);
}

test "decoder rejects malformed input" {
    // Bad magic.
    {
        const zeros: [header_size - 6]u8 = @splat('0');
        const bytes = "XXXXXX" ++ zeros;
        var decoder = Decoder.init(bytes);
        try testing.expectError(error.BadMagic, decoder.next());
    }
    // Truncated header.
    {
        var decoder = Decoder.init("070701");
        try testing.expectError(error.Truncated, decoder.next());
    }
    // Truncated name.
    {
        const bytes = "070701" ++
            "00000001" ++ "000081A4" ++
            "00000000" ++ "00000000" ++ "00000001" ++ "00000000" ++
            "00000000" ++ "00000000" ++ "00000000" ++ "00000000" ++ "00000000" ++
            "0000000A" ++ // claims a 10-byte name
            "00000000";
        var decoder = Decoder.init(bytes);
        try testing.expectError(error.Truncated, decoder.next());
    }
    // No trailer.
    {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var encoder = Encoder.init(&out.writer);
        try encoder.addFile("a", "x", 0o644);
        // Deliberately omit `finish`: the archive has no trailer.
        var decoder = Decoder.init(out.written());
        _ = (try decoder.next()) orelse return error.TestUnexpectedResult;
        try testing.expectError(error.Truncated, decoder.next());
    }
}

test "unknown file type is rejected on both sides" {
    try testing.expectError(error.UnknownFileType, kindOf(0x999999));

    const raw = "070701" ++
        "00000001" ++
        "00009999" ++ // no valid type bits
        "00000000" ++ "00000000" ++ "00000001" ++ "00000000" ++
        "00000000" ++ "00000000" ++ "00000000" ++ "00000000" ++ "00000000" ++
        "00000002" ++
        "00000000" ++
        "a\x00\x00\x00";
    var decoder = Decoder.init(raw);
    try testing.expectError(error.UnknownFileType, decoder.next());
}

test "directory and symlink helper defaults" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var encoder = Encoder.init(&out.writer);
    try encoder.addDirectory("bin", 0o755);
    try encoder.addSymlink("bin/sh", "busybox");
    try encoder.addCharDevice("dev/null", 0o666, 1, 3);
    try encoder.finish();

    var decoder = Decoder.init(out.written());
    const bin = (try decoder.next()) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Kind.directory, bin.kind);
    try testing.expectEqual(@as(u32, 2), bin.nlink);

    const sh = (try decoder.next()) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Kind.symlink, sh.kind);
    try testing.expectEqual(@as(u32, 0o777), sh.perms);
    try testing.expectEqualStrings("busybox", sh.data);
    try testing.expectEqual(@as(u32, 1), sh.nlink);

    const null_dev = (try decoder.next()) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Kind.char_device, null_dev.kind);
    try testing.expectEqual(@as(u32, 1), null_dev.rdev_major);
    try testing.expectEqual(@as(u32, 3), null_dev.rdev_minor);
}

test "concatenated archives decode as one stream" {
    // The kernel concatenates initramfs archives; entries from a later
    // archive override earlier ones by name.  The decoder must simply keep
    // going across the 512-byte boundary between them.
    var first: std.Io.Writer.Allocating = .init(testing.allocator);
    defer first.deinit();
    var first_encoder = Encoder.init(&first.writer);
    try first_encoder.addFile("init", "old", 0o755);
    try first_encoder.finish();

    var second: std.Io.Writer.Allocating = .init(testing.allocator);
    defer second.deinit();
    var second_encoder = Encoder.init(&second.writer);
    try second_encoder.addFile("init", "new", 0o755);
    try second_encoder.finish();

    const bytes = try std.mem.concat(testing.allocator, u8, &.{ first.written(), second.written() });
    defer testing.allocator.free(bytes);

    var decoder = Decoder.init(bytes);
    const a = (try decoder.next()) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("old", a.data);
    const b = (try decoder.next()) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("new", b.data);
    try testing.expect((try decoder.next()) == null);
}
