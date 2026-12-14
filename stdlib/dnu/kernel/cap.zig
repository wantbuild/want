const cap = @import("dnu/svc").cap;
pub const Server = cap.Server(root.Thread);
pub const Client = cap.Client;
const CapService = cap.Service(root.Thread);

const root = @import("root.zig");
const Kernel = root.Kernel;
const ID = root.ID;

/// Service is the kernel's side of the capability service. Its context is
/// the `*Kernel`, so one service owns every environment.
pub const Service = struct {
    const vtable: CapService.VTable = .{
        .mint_space = mint_space,
        .mount = mount,
        .unmount = unmount,
        .create = create,
        .getState = get_state,
        .waitFor = wait_for,
        .setState = set_state,
        .destroy = destroy,
        .space_refcount = space_refcount,
        .resolve = resolve,
        .schedSet = sched_set,
        .schedGet = sched_get,
        .schedUnset = sched_unset,
        .notify = notify,
        .currentSlice = current_slice,
        .irq_bind = irq_bind,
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

    fn resolve(ctx: ?*anyopaque, caller_id: ID, addr: u64) cap.Error!u64 {
        return kernelOf(ctx).resolveAddr(caller_id, addr) catch |err| cap.initSpace(err);
    }

    fn mount(ctx: ?*anyopaque, _: ID, target: ID, prefix: cap.MemPrefix, dst: cap.MemPrefix, len: u64) cap.Error!u64 {
        const n = @min(len, prefix.bytes());
        kernelOf(ctx).mount(target, dst.start, @as(u64, prefix.start), n) catch |err| return cap.initSpace(err);
        return n;
    }

    fn unmount(ctx: ?*anyopaque, _: ID, target: ID, dst: cap.MemPrefix) cap.Error!void {
        kernelOf(ctx).unmount(target, dst.start, dst.bytes()) catch |err| return cap.initSpace(err);
    }

    fn create(ctx: ?*anyopaque, caller_id: ID, control_block: cap.MemPrefix, config: ?cap.ECallConfig) cap.Error!ID {
        const k = kernelOf(ctx);
        const id = k.create(caller_id, @intCast(control_block.start), config) catch return error.NotMapped;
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
    fn wait_for(ctx: ?*anyopaque, caller_id: ID, target: ID) cap.Error!?u64 {
        return kernelOf(ctx).waitFor(caller_id, target);
    }

    fn set_state(ctx: ?*anyopaque, _: ID, target: ID, state: root.Thread) cap.Error!void {
        return kernelOf(ctx).setState(target, state);
    }

    fn destroy(ctx: ?*anyopaque, _: ID, target: ID) cap.Error!cap.MemPrefix {
        return kernelOf(ctx).destroy(target);
    }

    fn space_refcount(ctx: ?*anyopaque, _: ID, frame: cap.MemPrefix) cap.Error!u32 {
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
};
