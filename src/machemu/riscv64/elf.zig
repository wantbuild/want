//! elf loads a static riscv64 ELF image into a `Space`. Only static
//! ET_EXEC/ET_DYN images are handled (no interpreter, no dynamic linker),
//! which is what a usermode hart needs; the dynamic case belongs to a
//! userspace loader.
//!
//! Parsing is delegated to `std.elf`, which validates the header and iterates
//! the program headers. What the standard library has no generic facility for
//! is the load itself: mapping each `PT_LOAD` into a caller-provided address
//! space, so that loop lives here. Process-stack setup is OS ABI and lives
//! elsewhere.

const std = @import("std");
const root = @import("root.zig");

const Space = root.Space;

/// Error is what a load can report: the image's own rejections, plus whatever
/// mapping its pages can fail with.
pub const Error = error{
    NotElf,
    NotRiscv64,
    UnsupportedType,
    Truncated,
    SegmentOutsideFile,
    NoLoadableSegment,
} || Space.Error || std.mem.Allocator.Error;

/// load maps every PT_LOAD segment of `bytes` into `memory` and returns the
/// entry point. BSS (the part of p_memsz beyond p_filesz) is zeroed.
///
/// The pages come from `a`; a `Space` never creates memory of its own, so the
/// caller keeps the allocator alive as long as the mappings.
pub fn load(memory: *Space, a: std.mem.Allocator, bytes: []const u8) Error!u64 {
    const header = try readHeader(bytes);
    if (!header.is_64 or header.endian != .little) return error.NotElf;
    switch (header.type) {
        .EXEC, .DYN => {},
        else => return error.UnsupportedType,
    }
    if (header.machine != .RISCV) return error.NotRiscv64;

    // ProgramHeaderBufferIterator slices `bytes[phoff..]` without a bounds
    // check of its own, so vet the table before handing it the buffer.
    const table = std.math.mul(u64, header.phnum, @sizeOf(std.elf.Elf64.Phdr)) catch return error.Truncated;
    if (header.phoff > bytes.len or table > bytes.len - header.phoff) return error.Truncated;

    var loaded = false;
    var it = header.iterateProgramHeadersBuffer(bytes);
    while (it.next() catch return error.Truncated) |ph| {
        if (ph.type != .LOAD) continue;
        const end = std.math.add(u64, ph.offset, ph.filesz) catch return error.SegmentOutsideFile;
        if (end > bytes.len) return error.SegmentOutsideFile;
        // Reserve the whole segment (BSS included), then lay the file bytes
        // into it. Segments may share a page, so the pool reuses any page the
        // previous segment already mapped.
        try root.mapZeroed(a, memory, ph.vaddr, ph.memsz);
        try root.mapBytes(a, memory, ph.vaddr, bytes[@intCast(ph.offset)..@intCast(end)]);
        loaded = true;
    }
    if (!loaded) return error.NoLoadableSegment;
    return header.entry;
}

fn readHeader(bytes: []const u8) Error!std.elf.Header {
    var reader = std.Io.Reader.fixed(bytes);
    return std.elf.Header.read(&reader) catch |err| switch (err) {
        error.EndOfStream => error.Truncated,
        else => error.NotElf,
    };
}
