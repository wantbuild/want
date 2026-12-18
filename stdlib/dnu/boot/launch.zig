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
const page_bytes: u64 = 4096;

fn kernelOf(ctx: ?*anyopaque) *Kernel {
    return @ptrCast(@alignCast(ctx.?));
}

const vtable: launcher.KernelAPI.VTable = .{
    .create = create,
    .ptnodeCreate = ptnodeCreate,
    .mintLocal = mintLocal,
    .pass = pass,
    .ptnodeGet = ptnodeGet,
    .ptnodePutIndex = ptnodePutIndex,
    .ptnodePutEntry = ptnodePutEntry,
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

/// unseal decrypts a capability the boot minted for itself (id 0).
fn unseal(k: *Kernel, token: cap.Cap.Token) !cap.Cap {
    return cap.Cap.decrypt(&cap.deriveKey(k.secret, 0), token);
}

fn create(ctx: ?*anyopaque, parent: ID, control_block: u64, root_tok: ?cap.Cap.Token, config: ?cap.ECallConfig) anyerror!ID {
    const k = kernelOf(ctx);
    try k.reserve(control_block);
    var root_node: ?cap.PttNode = null;
    if (root_tok) |tok| root_node = (try unseal(k, tok)).target.ptnode;
    return k.create(parent, control_block, root_node, config);
}

fn ptnodeCreate(ctx: ?*anyopaque, caller: ID, mem: u64, pages: u16, level: u8) anyerror!cap.Cap.Token {
    const k = kernelOf(ctx);
    const log: u6 = @intCast(std.math.log2_int(u64, @as(u64, pages) * page_bytes));
    const info = try k.ptnodeCreate(caller, .{ .start = @intCast(mem), .log_size = log }, pages, level);
    const node_cap: cap.Cap = .{ .target = .{ .ptnode = .{
        .base = @intCast(info.base),
        .count = info.count,
        .level = @intCast(info.level),
        .read = true,
        .write = true,
        .execute = true,
    } }, .tag = .ptnode };
    return k.mint(node_cap, caller);
}

fn pass(ctx: ?*anyopaque, token: cap.Cap.Token, id: ID) anyerror!cap.Cap.Token {
    const k = kernelOf(ctx);
    return k.mint(try unseal(k, token), id);
}

fn ptnodeGet(ctx: ?*anyopaque, node: cap.Cap.Token, index: u16, slot: u16) anyerror!cap.Cap.Token {
    const k = kernelOf(ctx);
    const n = (try unseal(k, node)).target.ptnode;
    const info = try k.ptnodeGet(0, n, index, slot);
    const c: cap.Cap = switch (info.kind) {
        .frame => .{ .target = .{ .shared = .{
            .prefix = .{ .start = @intCast(info.phys), .log_size = @intCast(mach.Space.PAGE_LOG_BYTES + 9 * @as(u32, info.level)) },
            .read = info.read,
            .write = info.write,
            .execute = info.execute,
        } }, .tag = .mem },
        .node => .{ .target = .{ .ptnode = .{
            .base = @intCast(info.phys),
            .count = info.count,
            .level = @intCast(info.level),
            .read = info.read,
            .write = info.write,
            .execute = info.execute,
        } }, .tag = .ptnode },
        else => return error.Unsupported,
    };
    return k.mint(c, 0);
}

fn ptnodePutIndex(ctx: ?*anyopaque, node: cap.Cap.Token, index: u16, slot: u16, child: cap.Cap.Token, child_index: u16) anyerror!void {
    const k = kernelOf(ctx);
    try k.ptnodePutIndex(0, (try unseal(k, node)).target.ptnode, index, slot, (try unseal(k, child)).target.ptnode, child_index);
}

fn ptnodePutEntry(ctx: ?*anyopaque, node: cap.Cap.Token, index: u16, slot: u16, frame: cap.Cap.Token, frame_off: u32, prot: cap.Prot) anyerror!void {
    const k = kernelOf(ctx);
    try k.ptnodePutEntry(0, (try unseal(k, node)).target.ptnode, index, slot, (try unseal(k, frame)).target.shared.prefix, frame_off, prot);
}

fn mintLocal(ctx: ?*anyopaque, addr: u64) anyerror!cap.Cap.Token {
    const k = kernelOf(ctx);
    // `addr` is already the launcher's (resolved) address of the frame; the
    // boot names memory by hardware address, so no further translation.
    const c: cap.Cap = .{ .target = .{ .shared = .{
        .prefix = .{ .start = @intCast(addr), .log_size = 12 },
        .read = true,
        .write = true,
        .execute = false,
    } }, .tag = .mem };
    return k.mint(c, 0);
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
