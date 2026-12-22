const std = @import("std");
const zon = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const freestanding = target.result.os.tag == .freestanding;
    const wasm_level = if (freestanding) WasmLevel.v2_0 else b.option(WasmLevel, "wasm", "Wasm spec level (default 3.0)") orelse .v3_0;
    const wasi_level = if (freestanding) WasiLevel.p1 else b.option(WasiLevel, "wasi", "WASI version inclusion: none/p1/p2/p3 ordered tier (default p2; p3=Preview-3 async, ADR-0193)") orelse .p2;
    const engine_mode = if (freestanding) EngineMode.interp else b.option(EngineMode, "engine", "Engine selection (default both)") orelse .both;
    const enable_strip = b.option(bool, "strip", "Strip debug info from the CLI binary") orelse false;
    const strip_opt: ?bool = if (enable_strip) true else null;

    const sanitize = b.option(SanitizeMode, "sanitize", "Sanitizer (off / address / thread). Mac+Linux only.") orelse .off;
    const is_windows = target.result.os.tag == .windows;
    if (is_windows and sanitize != .off) {
        std.debug.panic("-Dsanitize={s} is not available on Windows targets (Mac+Linux only)", .{@tagName(sanitize)});
    }
    const sanitize_c: ?std.zig.SanitizeC = if (is_windows) null else switch (sanitize) {
        .off => null,
        .address => .full,
        .thread => null,
    };
    const sanitize_thread: ?bool = if (is_windows) null else switch (sanitize) {
        .off, .address => null,
        .thread => true,
    };
    const sanitize_opts: SanitizeOpts = .{ .c = sanitize_c, .thread = sanitize_thread };

    const trace_ringbuffer = b.option(bool, "trace-ringbuffer", "Compile in Diagnostic M3-a trace ringbuffer (default: false)") orelse false;
    const trace_stackprobe = b.option(bool, "trace-stackprobe", "Compile in the [stack_probe]/[d-165] JIT diagnostic prints (default: false)") orelse false;
    const bundle_compiler_rt = b.option(bool, "compiler-rt", "Bundle Zig compiler-rt into libzwasm.a (default: false; set true for external non-zig linkers)") orelse false;
    _ = bundle_compiler_rt;

    const enable_component = @intFromEnum(wasi_level) >= @intFromEnum(WasiLevel.p2);
    const enable_wasi_p3 = @intFromEnum(wasi_level) >= @intFromEnum(WasiLevel.p3);

    const options = b.addOptions();
    options.addOption(WasmLevel, "wasm_level", wasm_level);
    options.addOption(WasiLevel, "wasi_level", wasi_level);
    const runner_optimize: std.builtin.OptimizeMode = if (optimize == .debug) .safe else optimize;
    options.addOption(EngineMode, "engine_mode", engine_mode);
    options.addOption(std.builtin.OptimizeMode, "runner_engine_optimize", runner_optimize);
    options.addOption(bool, "trace_ringbuffer", trace_ringbuffer);
    options.addOption(bool, "trace_stackprobe", trace_stackprobe);
    options.addOption(bool, "enable_component", enable_component);
    options.addOption(bool, "enable_wasi_p3", enable_wasi_p3);
    options.addOption([]const u8, "version", zon.version);
    const build_options_mod = options.createModule();

    const core = b.addModule("zwasm", .{
        .root_source_file = b.path("src/zwasm.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_opt,
        .link_libc = !freestanding,
    });
    applySanitize(core, sanitize_opts);
    core.addImport("build_options", build_options_mod);
    if (!freestanding) core.addIncludePath(b.path("include"));
    core.addImport("zwasm", core);
}

pub const WasmLevel = enum { v1_0, v2_0, v3_0 };
pub const WasiLevel = enum { none, p1, p2, p3 };
pub const EngineMode = enum { interp, jit, both };
pub const SanitizeMode = enum { off, address, thread };

pub const SanitizeOpts = struct {
    c: ?std.zig.SanitizeC,
    thread: ?bool,
};

fn applySanitize(mod: *std.Build.Module, sopts: SanitizeOpts) void {
    if (sopts.c) |s| mod.sanitize_c = s;
    if (sopts.thread) |t| mod.sanitize_thread = t;
}
