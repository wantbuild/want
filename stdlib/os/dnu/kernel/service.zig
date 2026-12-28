//! service is the kernel's implementation of the aggregate `svc.kernel.Service`:
//! the capability, page-table, watch, async, and kernel-level handler vtables,
//! all erased against one `*Kernel` context. It replaces the old cap-only
//! `cap.zig`, which spoke the pre-split capability protocol.

const std = @import("std");
const svc = @import("dnu/svc");
const cap = svc.cap;
const pagetable = svc.pagetable;
const watch = svc.watch;
const devio = svc.devio;

const root = @import("root.zig");
const Kernel = root.Kernel;
const ID = root.ID;

/// Server and Client are the aggregate ends the kernel's environments speak to.
pub const Server = svc.kernel.Server;
pub const Client = svc.kernel.Client;

/// CapService is the (now empty) capability handler: `transfer` and `mem_size`
/// are answered by the cap server itself.
pub const CapService = cap.Service;

/// cap_vtable is empty; the cap server answers its two remaining operations
/// without a handler.
const cap_vtable: cap.Service.VTable = .{};

const page_table_vtable: pagetable.Service.VTable = .{
    .ptnode_create = ptnode_create,
    .ptnode_destroy = ptnode_destroy,
    .ptnode_put_entry = ptnode_put_entry,
    .ptnode_put_range = ptnode_put_range,
    .ptnode_put_block = ptnode_put_block,
    .ptnode_put_index = ptnode_put_index,
    .ptnode_get = ptnode_get,
    .ptnode_list = ptnode_list,
    .ptnode_delete = ptnode_delete,
    .ptnode_delete_range = ptnode_delete_range,
    .tlb_flush = tlb_flush,
    .refcount = refcount,
    .getSpan = get_span,
};

/// devio_vtable routes device interrupts and doorbell lines.
const devio_vtable: devio.Service.VTable = .{
    .bind = devio_bind,
    .unbind = devio_unbind,
    .notify = devio_notify,
};

/// async_vtable powers the kernel's `waitFor`/`notify` primitive.
const async_vtable: svc.kernel.AsyncService.VTable = .{
    .waitFor = wait_for,
    .notify = notify,
};

/// watch_vtable is a placeholder until the lent-memory watch store lands. It
/// refuses registrations and lends rather than silently dropping them.
const watch_vtable: watch.Handler.VTable = .{
    .watch = watch_refuse,
    .subscribe = watch_refuse,
    .unsubscribe = watch_ignore,
    .give = watch_refuse_give,
    .take = watch_refuse_take,
    .reset = watch_reset_ignore,
};

const kernel_vtable: svc.kernel.Service.VTable = .{
    .whoami = whoami,
    .create = create,
    .destroy = destroy,
    .setState = set_state,
    .getState = get_state,
    .get_root = get_root,
    .set_root = set_root,
    .currentSlice = current_slice,
    .schedSet = sched_set,
    .schedGet = sched_get,
    .schedUnset = sched_unset,
    .getComputeByCore = get_compute_by_core,
};

/// service erases a `Kernel` and this vtable for the aggregate kernel server.
pub fn service(kernel: *Kernel) svc.kernel.Service {
    return .{
        .cap = cap.Service.init(kernel, &cap_vtable),
        .page_table = pagetable.Service.init(kernel, &page_table_vtable),
        .watch = watch.Handler.init(kernel, &watch_vtable),
        .devio = devio.Service.init(kernel, &devio_vtable),
        .async = svc.kernel.AsyncService.init(kernel, &async_vtable),
        .ctx = kernel,
        .vtable = &kernel_vtable,
    };
}

fn kernelOf(ctx: ?*anyopaque) *Kernel {
    return @ptrCast(@alignCast(ctx.?));
}

/// whoami reports the kernel's identity and seals an all-permissions
/// capability naming it under the kernel secret.
fn whoami(ctx: ?*anyopaque, caller_id: ID) cap.Error!svc.kernel.IdentityCap {
    const k = kernelOf(ctx);
    const c: cap.Cap = .{ .target = .{ .iden = .{
        .id = caller_id,
        .exec = true,
        .mount = true,
        .unmount = true,
        .get_state = true,
        .set_state = true,
        .destroy = true,
        .root = true,
    } }, .tag = .iden };
    return .{ .id = caller_id, .cap = c.encrypt(&cap.deriveKey(k.secret, caller_id)) };
}

fn create(ctx: ?*anyopaque, caller_id: ID, control_block: cap.MemPrefix, control_block_off: u32, ptnode_root: ?cap.PttNode, config: ?svc.kernel.ECallConfig) cap.Error!ID {
    const k = kernelOf(ctx);
    const start = @as(u64, control_block.start) + @as(u64, control_block_off) * root.Space.PAGE_BYTES;
    const id = k.create(caller_id, @intCast(start), ptnode_root, config) catch return error.NotMapped;
    // Every environment gets the kernel service, at the address its creator
    // uses, so a child can manage its own memory and children.
    if (k.serviceAddr(caller_id)) |addr| {
        k.attachKernelServer(id, addr) catch return error.NotMapped;
    }
    return id;
}

fn get_state(ctx: ?*anyopaque, _: ID, target: ID) cap.Error!root.Thread {
    return kernelOf(ctx).getState(target);
}

/// wait_for reports the status when `target` has already halted, or records
/// the caller as a waiter and returns null to tell the async server to hold
/// the request until it does.
fn wait_for(ctx: ?*anyopaque, caller_id: ID, target: ID) cap.Error!?svc.kernel.Stop {
    return kernelOf(ctx).waitFor(caller_id, target);
}

fn set_state(ctx: ?*anyopaque, _: ID, target: ID, state: root.Thread) cap.Error!void {
    return kernelOf(ctx).setState(target, state);
}

fn destroy(ctx: ?*anyopaque, _: ID, target: ID) cap.Error!cap.MemPrefix {
    return kernelOf(ctx).destroy(target);
}

fn sched_set(ctx: ?*anyopaque, _: ID, target: ID, slice: cap.ComputeSlice) cap.Error!void {
    kernelOf(ctx).schedSet(slice, target) catch return error.NotScheduled;
}

fn sched_get(ctx: ?*anyopaque, _: ID, slice: cap.ComputeSlice) cap.Error!?cap.Identity {
    return kernelOf(ctx).schedGet(slice) catch return error.NotScheduled;
}

fn sched_unset(ctx: ?*anyopaque, _: ID, target: ID, slice: cap.ComputeSlice) cap.Error!void {
    kernelOf(ctx).schedUnset(slice, target) catch return error.NotScheduled;
}

/// get_compute_by_core reads where `target` is scheduled on `core` and returns
/// the part of that span inside the requested window.
fn get_compute_by_core(ctx: ?*anyopaque, _: ID, target: ID, core: u32, offset: u32, len: u32) cap.Error!cap.ComputeSlice {
    return kernelOf(ctx).computeIn(target, core, offset, len) catch return error.NoComputeFound;
}

fn notify(ctx: ?*anyopaque, caller_id: ID, addr: u64, num_waiter: u32) cap.Error!void {
    kernelOf(ctx).notify(caller_id, addr, num_waiter);
}

fn current_slice(ctx: ?*anyopaque, caller_id: ID) cap.Error!cap.ComputeSlice {
    return kernelOf(ctx).currentSlice(caller_id) catch return error.NotScheduled;
}

/// devio_bind routes an IRQ or device watch line to a guest wake word.
fn devio_bind(ctx: ?*anyopaque, caller_id: ID, line: devio.Line, word: u64) cap.Error!void {
    if (line.kind != .irq) return error.NotAvailable;
    kernelOf(ctx).bindIrq(caller_id, line.line, word) catch |err| switch (err) {
        error.EnvNotFound, error.NotMapped => return error.NotMapped,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

fn devio_unbind(ctx: ?*anyopaque, caller_id: ID, line: devio.Line) cap.Error!void {
    if (line.kind != .irq) return error.NotAvailable;
    kernelOf(ctx).unbindIrq(caller_id, line.line) catch |err| switch (err) {
        error.NotMapped => return error.NotMapped,
        error.PermissionDenied => return error.PermissionDenied,
    };
}

fn devio_notify(ctx: ?*anyopaque, caller_id: ID, line: devio.Line, num_waiters: u32) cap.Error!void {
    _ = num_waiters;
    if (line.kind != .doorbell) return error.NotAvailable;
    kernelOf(ctx).notifyLine(caller_id, line.line) catch |err| switch (err) {
        error.NotAvailable => return error.NotAvailable,
        error.EnvNotFound => return error.NotMapped,
    };
}

fn get_root(ctx: ?*anyopaque, caller_id: ID, target: ID) cap.Error!pagetable.NodeInfo {
    _ = caller_id;
    return kernelOf(ctx).getRoot(target);
}

fn set_root(ctx: ?*anyopaque, caller_id: ID, target: ID, ptnode_root: cap.PttNode) cap.Error!void {
    _ = caller_id;
    return kernelOf(ctx).setRoot(target, ptnode_root);
}

fn ptnode_create(ctx: ?*anyopaque, memory: cap.MemPrefix, count: u16, level: u8, frame_off: u32) cap.Error!pagetable.NodeInfo {
    const bytes = @as(u64, count) * root.Space.PAGE_BYTES;
    const prefix = cap.MemPrefix{
        .start = @intCast(@as(u64, memory.start) + @as(u64, frame_off) * root.Space.PAGE_BYTES),
        .log_size = @intCast(std.math.log2_int(u64, bytes)),
    };
    return kernelOf(ctx).ptnodeCreate(0, prefix, count, level);
}

fn ptnode_destroy(ctx: ?*anyopaque, node: cap.PttNode) cap.Error!cap.MemPrefix {
    return kernelOf(ctx).ptnodeDestroy(0, node);
}

fn ptnode_put_entry(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, prot: pagetable.Prot) cap.Error!void {
    return kernelOf(ctx).ptnodePutEntry(0, node, index, slot, frame, frame_off, prot);
}

fn ptnode_put_range(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, count: u16, prot: pagetable.Prot) cap.Error!void {
    return kernelOf(ctx).ptnodePutRange(0, node, index, slot, frame, frame_off, count, prot);
}

fn ptnode_put_block(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, level: u8, prot: pagetable.Prot) cap.Error!void {
    return kernelOf(ctx).ptnodePutBlock(0, node, index, slot, frame, frame_off, @intCast(level), prot);
}

fn ptnode_put_index(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16, child: cap.PttNode, child_index: u16) cap.Error!void {
    return kernelOf(ctx).ptnodePutIndex(0, node, index, slot, child, child_index);
}

fn ptnode_get(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16) cap.Error!pagetable.EntryInfo {
    return kernelOf(ctx).ptnodeGet(0, node, index, slot);
}

fn ptnode_list(ctx: ?*anyopaque, node: cap.PttNode, index: u16, offset: u16, count: u16) cap.Error!pagetable.ListResult {
    return kernelOf(ctx).ptnodeList(0, node, index, offset, count);
}

fn ptnode_delete(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16) cap.Error!void {
    return kernelOf(ctx).ptnodeDelete(0, node, index, slot);
}

fn ptnode_delete_range(ctx: ?*anyopaque, node: cap.PttNode, index: u16, slot: u16, count: u16) cap.Error!void {
    return kernelOf(ctx).ptnodeDeleteRange(0, node, index, slot, count);
}

fn tlb_flush(ctx: ?*anyopaque, addr: u64, len: u64) cap.Error!void {
    kernelOf(ctx).shootdownTlb(addr, len);
    return;
}

fn refcount(ctx: ?*anyopaque, frame: cap.MemPrefix) cap.Error!i64 {
    return kernelOf(ctx).spaceRefcount(frame);
}

/// get_span names the contiguous hardware run behind the caller's `[addr, addr+len)`.
fn get_span(ctx: ?*anyopaque, node: cap.PttNode, addr: u64, len: u64) cap.Error!cap.MemPrefix {
    return kernelOf(ctx).spanFrom(node, addr, len);
}

// The watch store is not built yet; these keep the aggregate handler honest
// until `watch.zig` lands.

fn watch_refuse(ctx: ?*anyopaque, caller_id: ID, w: watch.WatchAny) anyerror!void {
    _ = ctx;
    _ = caller_id;
    _ = w;
    return error.OutOfMemory;
}

fn watch_ignore(ctx: ?*anyopaque, caller_id: ID, w: watch.WatchAny) anyerror!void {
    _ = ctx;
    _ = caller_id;
    _ = w;
}

fn watch_reset_ignore(ctx: ?*anyopaque, caller_id: ID) anyerror!void {
    _ = ctx;
    _ = caller_id;
}

fn watch_refuse_give(ctx: ?*anyopaque, caller_id: ID, mem: cap.MemPrefix) anyerror!u64 {
    _ = ctx;
    _ = caller_id;
    _ = mem;
    return error.OutOfMemory;
}

fn watch_refuse_take(ctx: ?*anyopaque, caller_id: ID, pages: u32) anyerror!cap.MemPrefix {
    _ = ctx;
    _ = caller_id;
    _ = pages;
    return error.NoEmptyPages;
}
