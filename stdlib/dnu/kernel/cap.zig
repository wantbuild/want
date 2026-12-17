const cap = @import("dnu/svc").cap;
pub const Server = cap.Server(root.Thread);
pub const Client = cap.Client;
const CapService = cap.Service(root.Thread);

const root = @import("root.zig");
const mach = @import("dnu/mach");
const Kernel = root.Kernel;
const ID = root.ID;

/// Service is the kernel's side of the capability service. Its context is
/// the `*Kernel`, so one service owns every environment.
pub const Service = struct {
    const vtable: CapService.VTable = .{
        .mint_space = mint_space,
        .create = create,
        .getState = get_state,
        .waitFor = wait_for,
        .setState = set_state,
        .destroy = destroy,
        .space_refcount = space_refcount,
        .schedSet = sched_set,
        .schedGet = sched_get,
        .schedUnset = sched_unset,
        .notify = notify,
        .currentSlice = current_slice,
        .irq_bind = irq_bind,
        .get_root = get_root,
        .set_root = set_root,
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
    };

    /// service erases a `Kernel` and this vtable for the cap server.
    pub fn service(kernel: *Kernel) CapService {
        return .init(kernel, &vtable);
    }

    fn kernelOf(ctx: ?*anyopaque) *Kernel {
        return @ptrCast(@alignCast(ctx.?));
    }

    /// mint_space resolves a range in the caller's own space to the hardware
    /// pages behind it. `svc.cap.span` is still typed against the emulator's
    /// `Space`, so the kernel cannot call it yet; nothing here relies on it.
    fn mint_space(ctx: ?*anyopaque, caller_id: ID, addr: u64, len: u64) cap.Error!cap.MemPrefix {
        return kernelOf(ctx).mintSpace(caller_id, addr, len);
    }

    fn create(ctx: ?*anyopaque, caller_id: ID, control_block: cap.MemPrefix, ptnode_root: ?cap.PttNode, config: ?cap.ECallConfig) cap.Error!ID {
        const k = kernelOf(ctx);
        const id = k.create(caller_id, @intCast(control_block.start), ptnode_root, config) catch return error.NotMapped;
        // Every environment gets the capability service, at the address its
        // creator uses, so a child can manage its own memory and children.
        if (k.capAddr(caller_id)) |addr| {
            k.attachCapServer(id, addr) catch return error.NotMapped;
        }
        return id;
    }

    fn get_state(ctx: ?*anyopaque, _: ID, target: ID) cap.Error!root.Thread {
        return kernelOf(ctx).getState(target);
    }

    /// wait_for reports the status when `target` has already halted, or records
    /// the caller as a waiter and returns null to tell the capability server to
    /// hold the request until it does.
    fn wait_for(ctx: ?*anyopaque, caller_id: ID, target: ID) cap.Error!?cap.Stop {
        return kernelOf(ctx).waitFor(caller_id, target);
    }

    fn set_state(ctx: ?*anyopaque, _: ID, target: ID, state: root.Thread) cap.Error!void {
        return kernelOf(ctx).setState(target, state);
    }

    fn destroy(ctx: ?*anyopaque, _: ID, target: ID) cap.Error!cap.MemPrefix {
        return kernelOf(ctx).destroy(target);
    }

    fn space_refcount(ctx: ?*anyopaque, _: ID, frame: cap.MemPrefix) cap.Error!i64 {
        return kernelOf(ctx).spaceRefcount(frame);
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

    fn notify(ctx: ?*anyopaque, caller_id: ID, addr: u64, num_waiter: u32) cap.Error!void {
        kernelOf(ctx).notify(caller_id, addr, num_waiter);
    }

    fn current_slice(ctx: ?*anyopaque, caller_id: ID) cap.Error!cap.ComputeSlice {
        return kernelOf(ctx).currentSlice(caller_id) catch return error.NotScheduled;
    }

    /// irq_bind routes a device interrupt to a futex word in the caller's
    /// space, so the caller can sleep on the word and never handle the
    /// interrupt. The interrupt capability is the authority; the kernel only
    /// turns the number it names into a route.
    fn irq_bind(ctx: ?*anyopaque, caller_id: ID, irq: u32, word: u64) cap.Error!void {
        kernelOf(ctx).bindIrq(caller_id, irq, word) catch |err| switch (err) {
            error.EnvNotFound, error.NotMapped => return error.NotMapped,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    fn get_root(ctx: ?*anyopaque, caller_id: ID, target: ID) cap.Error!cap.NodeInfo {
        _ = caller_id;
        return kernelOf(ctx).getRoot(target);
    }

    fn set_root(ctx: ?*anyopaque, caller_id: ID, target: ID, ptnode_root: cap.PttNode) cap.Error!void {
        _ = caller_id;
        return kernelOf(ctx).setRoot(target, ptnode_root);
    }

    fn ptnode_create(ctx: ?*anyopaque, caller_id: ID, memory: cap.MemPrefix, count: u16, level: u8) cap.Error!cap.NodeInfo {
        return kernelOf(ctx).ptnodeCreate(caller_id, memory, count, level);
    }

    fn ptnode_destroy(ctx: ?*anyopaque, caller_id: ID, node: cap.PttNode) cap.Error!cap.MemPrefix {
        return kernelOf(ctx).ptnodeDestroy(caller_id, node);
    }

    fn ptnode_put_entry(ctx: ?*anyopaque, caller_id: ID, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, prot: cap.Prot) cap.Error!void {
        return kernelOf(ctx).ptnodePutEntry(caller_id, node, index, slot, frame, frame_off, prot);
    }

    fn ptnode_put_range(ctx: ?*anyopaque, caller_id: ID, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, count: u16, prot: cap.Prot) cap.Error!void {
        return kernelOf(ctx).ptnodePutRange(caller_id, node, index, slot, frame, frame_off, count, prot);
    }

    fn ptnode_put_block(ctx: ?*anyopaque, caller_id: ID, node: cap.PttNode, index: u16, slot: u16, frame: cap.MemPrefix, frame_off: u32, level: u8, prot: cap.Prot) cap.Error!void {
        return kernelOf(ctx).ptnodePutBlock(caller_id, node, index, slot, frame, frame_off, @intCast(level), prot);
    }

    fn ptnode_put_index(ctx: ?*anyopaque, caller_id: ID, node: cap.PttNode, index: u16, slot: u16, child: cap.PttNode, child_index: u16) cap.Error!void {
        return kernelOf(ctx).ptnodePutIndex(caller_id, node, index, slot, child, child_index);
    }

    fn ptnode_get(ctx: ?*anyopaque, caller_id: ID, node: cap.PttNode, index: u16, slot: u16) cap.Error!cap.EntryInfo {
        return kernelOf(ctx).ptnodeGet(caller_id, node, index, slot);
    }

    fn ptnode_list(ctx: ?*anyopaque, caller_id: ID, node: cap.PttNode, index: u16, offset: u16, count: u16) cap.Error!cap.ListResult {
        return kernelOf(ctx).ptnodeList(caller_id, node, index, offset, count);
    }

    fn ptnode_delete(ctx: ?*anyopaque, caller_id: ID, node: cap.PttNode, index: u16, slot: u16) cap.Error!void {
        return kernelOf(ctx).ptnodeDelete(caller_id, node, index, slot);
    }

    fn ptnode_delete_range(ctx: ?*anyopaque, caller_id: ID, node: cap.PttNode, index: u16, slot: u16, count: u16) cap.Error!void {
        return kernelOf(ctx).ptnodeDeleteRange(caller_id, node, index, slot, count);
    }

    fn tlb_flush(ctx: ?*anyopaque, caller_id: ID, addr: u64, len: u64) cap.Error!void {
        _ = caller_id;
        kernelOf(ctx).shootdownTlb(addr, len);
        return;
    }
};
