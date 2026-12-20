//! elf is a small, dependency-free parser for static 64-bit little-endian ELF
//! images. It is architecture-agnostic on purpose: callers that need to load a
//! guest image for a *different* machine than the host use this rather than
//! `mach`'s per-target loader, which validates against the compile target.
//!
//! It does not allocate the image or map memory. `parse` validates the header
//! and program header table, resolves the machine, and returns the PT_LOAD
//! spans as views into the caller's bytes; the caller decides what to do with
//! them (map them into a `Space`, pack them into `utasks.Mount`s, ...).

const std = @import("std");

/// Arch is the processor family an image targets.
pub const Arch = enum {
    riscv64,
    x86_64,
    aarch64,
    other,

    /// machine returns the ELF `e_machine` value this arch expects.
    pub fn machine(self: Arch) std.elf.EM {
        return switch (self) {
            .riscv64 => .RISCV,
            .x86_64 => .X86_64,
            .aarch64 => .AARCH64,
            .other => .NONE,
        };
    }

    /// fromMachine maps an ELF `e_machine` to an `Arch`.
    pub fn fromMachine(m: std.elf.EM) Arch {
        return switch (m) {
            .RISCV => .riscv64,
            .X86_64 => .x86_64,
            .AARCH64 => .aarch64,
            else => .other,
        };
    }
};

/// Error is what `parse` rejects an image with.
pub const Error = error{
    NotElf,
    Not64Bit,
    NotLittleEndian,
    UnsupportedType,
    Truncated,
    SegmentOutsideFile,
    NoLoadableSegment,
    TooManySegments,
} || std.mem.Allocator.Error;

/// Segment is one PT_LOAD span, as offsets into the source bytes. `offset` and
/// `filesz` name the file-backed bytes; `memsz` is the in-memory size, so the
/// tail `memsz - filesz` is BSS.
pub const Segment = struct {
    /// vaddr is the segment's virtual address (`p_vaddr`).
    vaddr: u64,
    /// paddr is the segment's load address (`p_paddr`); equal to vaddr for
    /// ordinary images, and distinct for kernels linked at a high VMA with a
    /// low physical load address.
    paddr: u64,
    /// offset and filesz are the file-backed slice.
    offset: u64,
    filesz: u64,
    /// memsz is the in-memory size, `filesz` plus BSS.
    memsz: u64,
    /// flags is the `p_flags` access mask (read/write/execute).
    flags: std.elf.PF,

    /// bytes returns the file-backed part of the segment in `image`.
    pub fn bytes(self: Segment, image: []const u8) []const u8 {
        return image[@intCast(self.offset)..][0..@intCast(self.filesz)];
    }
};

/// Image is the parsed image: the target, the entry point, and the loadable
/// segments in program-header order.
pub const Image = struct {
    arch: Arch,
    entry: u64,
    segments: []const Segment,
};

/// maxSegments bounds a parsed image's PT_LOAD count.
pub const maxSegments = 16;

/// parse validates `bytes` as a static 64-bit little-endian ELF and returns its
/// entry and loadable segments. `alloc` owns the returned segment slice.
///
/// Only ET_EXEC and ET_DYN are accepted; a dynamic image's interpreter is the
/// caller's problem, not a static loader's.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8) Error!Image {
    var reader = std.Io.Reader.fixed(bytes);
    const header = std.elf.Header.read(&reader) catch |err| switch (err) {
        error.EndOfStream => return error.Truncated,
        else => return error.NotElf,
    };
    if (!header.is_64) return error.Not64Bit;
    if (header.endian != .little) return error.NotLittleEndian;
    switch (header.type) {
        .EXEC, .DYN => {},
        else => return error.UnsupportedType,
    }
    const phentsize = @as(u64, header.phentsize);
    if (phentsize < @sizeOf(std.elf.Elf64.Phdr)) return error.Truncated;
    const table_len = std.math.mul(u64, header.phnum, phentsize) catch return error.Truncated;
    if (header.phoff > bytes.len or table_len > bytes.len - header.phoff) return error.Truncated;

    var segments: [maxSegments]Segment = undefined;
    var n: usize = 0;
    var it = header.iterateProgramHeadersBuffer(bytes);
    while (it.next() catch return error.Truncated) |ph| {
        if (ph.type != .LOAD) continue;
        const end = std.math.add(u64, ph.offset, ph.filesz) catch return error.SegmentOutsideFile;
        if (end > bytes.len) return error.SegmentOutsideFile;
        if (n == maxSegments) return error.TooManySegments;
        segments[n] = .{
            .vaddr = ph.vaddr,
            .paddr = ph.paddr,
            .offset = ph.offset,
            .filesz = ph.filesz,
            .memsz = ph.memsz,
            .flags = ph.flags,
        };
        n += 1;
    }
    if (n == 0) return error.NoLoadableSegment;

    const out = try alloc.dupe(Segment, segments[0..n]);
    return .{
        .arch = Arch.fromMachine(header.machine),
        .entry = header.entry,
        .segments = out,
    };
}

const testing = std.testing;

test "parse rejects a non-ELF buffer" {
    var buf: [64]u8 = @splat(0);
    try testing.expectError(error.NotElf, parse(testing.allocator, &buf));
}

test "parse rejects a truncated header" {
    try testing.expectError(error.Truncated, parse(testing.allocator, "\x7fELF"));
}
