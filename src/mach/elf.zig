//! elf loads a static riscv64 ELF image into a `mach` `Space`. Only static
//! ET_EXEC/ET_DYN images are handled (no interpreter, no dynamic linker), which
//! is what a usermode process needs; the dynamic case belongs to a userspace
//! loader.
//!
//! Parsing is delegated to `std.elf`, which validates the header and iterates
//! the program headers. What the standard library has no generic facility for
//! is the load itself: mapping each `PT_LOAD` into a caller-provided address
//! space, so that loop lives here. Process-stack setup is OS ABI and lives with
//! the caller.

const std = @import("std");
const builtin = @import("builtin");

/// Fault is the target `Space`'s rejection set; the loader's errors include it
/// because loading maps pages.
const Fault = switch (builtin.cpu.arch) {
    .riscv64 => @import("riscv64.zig").Fault,
    .x86_64 => @import("amd64.zig").Fault,
    .aarch64 => @import("arm64.zig").Fault,
    else => @compileError("elf: no Fault for " ++ @tagName(builtin.cpu.arch)),
};

/// machine is the ELF machine a userspace image must carry for this target.
const machine: std.elf.EM = switch (builtin.cpu.arch) {
    .riscv64 => .RISCV,
    .x86_64 => .X86_64,
    .aarch64 => .AARCH64,
    else => @compileError("elf: no machine for " ++ @tagName(builtin.cpu.arch)),
};

/// Error is what a load can report: the image's own rejections, plus whatever
/// mapping its pages can fail with.
pub const Error = error{
    NotElf,
    UnsupportedMachine,
    UnsupportedType,
    Truncated,
    SegmentOutsideFile,
    NoLoadableSegment,
    TooManySegments,
    RegionTooSmall,
} || Fault || std.mem.Allocator.Error;

/// load maps every PT_LOAD segment of `bytes` into `space` and returns the
/// entry point. BSS (the part of p_memsz beyond p_filesz) is zeroed.
///
/// The pages come from `a`; a `Space` never creates memory of its own, so the
/// caller keeps the allocator alive as long as the mappings. The pages are
/// 4 KiB-aligned, because `space` stores a real physical page number for each.
pub fn load(space: anytype, a: std.mem.Allocator, bytes: []const u8) Error!u64 {
    const header = try readHeader(bytes);
    if (!header.is_64 or header.endian != .little) return error.NotElf;
    switch (header.type) {
        .EXEC, .DYN => {},
        else => return error.UnsupportedType,
    }
    if (header.machine != machine) return error.UnsupportedMachine;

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
        // Reserve the whole segment (BSS included), then lay the file bytes in.
        // Segments may share a page, so a page already mapped is reused.
        try mapRange(space, a, ph.vaddr, ph.memsz, bytes[@intCast(ph.offset)..@intCast(end)]);
        loaded = true;
    }
    if (!loaded) return error.NoLoadableSegment;
    return header.entry;
}

/// Segment is one loaded PT_LOAD: the page-aligned guest address its span maps
/// at, the physical address of the span in the caller's region, and the span's
/// length in bytes.
pub const Segment = struct {
    at: u64,
    start: u64,
    bytes: u64,
};

/// Loaded is what `loadInto` returns: the entry point, the spans to mount, and
/// how much of the region the load consumed.
pub const Loaded = struct {
    entry: u64,
    segments: []Segment,
    used: usize,
};

/// loadInto copies every PT_LOAD segment of `bytes` into `region`, each at its
/// own page-aligned offset, and returns the entry and the spans to `mount`.
/// The region is the caller's, so this allocates nothing: the kernel is
/// machine mode, so the span addresses are physical and can be filled directly.
/// Each span is zeroed first, so the segment's page head and its BSS come out
/// correct.
pub fn loadInto(region: []align(4096) u8, bytes: []const u8, out: []Segment) Error!Loaded {
    const header = try readHeader(bytes);
    if (!header.is_64 or header.endian != .little) return error.NotElf;
    switch (header.type) {
        .EXEC, .DYN => {},
        else => return error.UnsupportedType,
    }
    if (header.machine != machine) return error.UnsupportedMachine;

    const table = std.math.mul(u64, header.phnum, @sizeOf(std.elf.Elf64.Phdr)) catch return error.Truncated;
    if (header.phoff > bytes.len or table > bytes.len - header.phoff) return error.Truncated;

    var cursor: usize = 0;
    var n: usize = 0;
    var it = header.iterateProgramHeadersBuffer(bytes);
    while (it.next() catch return error.Truncated) |ph| {
        if (ph.type != .LOAD) continue;
        if (n == out.len) return error.TooManySegments;
        const end = std.math.add(u64, ph.offset, ph.filesz) catch return error.SegmentOutsideFile;
        if (end > bytes.len) return error.SegmentOutsideFile;

        const head: u64 = ph.vaddr & (PAGE_BYTES - 1);
        const mem_end = std.math.add(u64, head, ph.memsz) catch return error.SegmentOutsideFile;
        const span_len: u64 = std.mem.alignForward(u64, mem_end, PAGE_BYTES);
        const aligned = std.mem.alignForward(usize, cursor, PAGE_BYTES);
        if (aligned + span_len > region.len) return error.RegionTooSmall;

        const span = region[aligned..][0..@intCast(span_len)];
        @memset(span, 0);
        @memcpy(span[@intCast(head)..][0..@intCast(ph.filesz)], bytes[@intCast(ph.offset)..@intCast(end)]);
        out[n] = .{ .at = ph.vaddr - head, .start = @intFromPtr(span.ptr), .bytes = span_len };
        n += 1;
        cursor = aligned + @as(usize, @intCast(span_len));
    }
    if (n == 0) return error.NoLoadableSegment;
    return .{ .entry = header.entry, .segments = out[0..n], .used = cursor };
}

/// PAGE_BYTES is the page size a segment is aligned on.
const PAGE_BYTES = 4096;

fn readHeader(bytes: []const u8) Error!std.elf.Header {
    var reader = std.Io.Reader.fixed(bytes);
    return std.elf.Header.read(&reader) catch |err| switch (err) {
        error.EndOfStream => error.Truncated,
        else => error.NotElf,
    };
}

/// mapRange brings the pages covering `[at, at + len)` into `space`, taking the
/// missing ones from `a`, then copies `bytes` in at `at`.
fn mapRange(space: anytype, a: std.mem.Allocator, at: u64, len: u64, bytes: []const u8) Error!void {
    const S = @TypeOf(space.*);
    const page_bytes: u64 = S.PAGE_BYTES;
    if (len == 0) return;
    const end = std.math.add(u64, at, len) catch return error.BadAddress;
    var page_at = std.mem.alignBackward(u64, at, page_bytes);
    const page_end = std.mem.alignForward(u64, end, page_bytes);
    while (page_at < page_end) : (page_at += page_bytes) {
        if (space.isMapped(page_at)) continue;
        try space.mapPageAt(page_at, try allocPage(S, a));
    }
    try space.copyIn(at, bytes);
}

/// allocPage returns one zeroed, page-aligned page for mapping into a `space`
/// of type `S`.
pub fn allocPage(comptime S: type, a: std.mem.Allocator) Error!*S.Page {
    const n: usize = @intCast(S.PAGE_BYTES);
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(n), n);
    @memset(bytes, 0);
    return @ptrCast(@alignCast(bytes.ptr));
}
