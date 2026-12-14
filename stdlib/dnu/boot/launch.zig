//! launch is the boot's adapter over the generic launcher. The launcher itself
//! lives in `dnu/launch/launch.zig`; this file supplies the `KernelAPI`
//! implementation backed by a machine-mode `kernel.Kernel`.

const std = @import("std");
const mach = @import("dnu/mach");
const svc = @import("dnu/svc");
const cap = svc.cap;
const root = @import("dnu/kernel");
const launcher = @import("dnu/launch");

const Kernel = root.Kernel;
const ID = root.ID;

fn kernelOf(ctx: ?*anyopaque) *Kernel {
    return @ptrCast(@alignCast(ctx.?));
}

const vtable: launcher.KernelAPI.VTable = .{
    .create = create,
    .mount = mount,
    .attachCapServer = attachCapServer,
    .getState = getState,
    .setState = setState,
    .schedSet = schedSet,
    .run = run,
    .mint = mint,
    .random = random,
};

/// kernelAPI erases a `*Kernel` for the generic launcher.
pub fn kernelAPI(k: *Kernel) launcher.KernelAPI {
    return .{ .userdata = k, .vtable = &vtable };
}

/// launch builds and runs the environment `image` describes in the environment
/// `config` provides, returning the status it left in a0.
pub fn launch(k: *Kernel, config: launcher.Config, image: launcher.Image) !u64 {
    return launcher.launch(kernelAPI(k), config, image);
}

fn create(ctx: ?*anyopaque, parent: ID, control_block: u64, config: ?cap.ECallConfig) anyerror!ID {
    const k = kernelOf(ctx);
    try k.reserve(control_block);
    return k.create(parent, control_block, config);
}

fn mount(ctx: ?*anyopaque, id: ID, at: u64, hw: u64, bytes: u64) anyerror!void {
    try kernelOf(ctx).mount(id, at, hw, bytes);
}

fn attachCapServer(ctx: ?*anyopaque, id: ID, addr: u64) anyerror!void {
    try kernelOf(ctx).attachCapServer(id, addr);
}

fn getState(ctx: ?*anyopaque, id: ID) anyerror!mach.Thread {
    return kernelOf(ctx).getState(id);
}

fn setState(ctx: ?*anyopaque, id: ID, state: mach.Thread) anyerror!void {
    try kernelOf(ctx).setState(id, state);
}

fn schedSet(ctx: ?*anyopaque, slice: cap.ComputeSlice, id: ID) anyerror!void {
    try kernelOf(ctx).schedSet(slice, id);
}

fn run(ctx: ?*anyopaque, id: ID) anyerror!void {
    _ = id;
    try kernelOf(ctx).run(0);
}

fn mint(ctx: ?*anyopaque, c: cap.Cap, id: ID) anyerror!cap.Cap.Token {
    return kernelOf(ctx).mint(c, id);
}

fn random(ctx: ?*anyopaque, buf: []u8) anyerror!void {
    try kernelOf(ctx).env.random(buf);
}
