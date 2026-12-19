//! launch is the boot's adapter over the generic launcher. The launcher itself
//! lives in `dnu/launch/launch.zig`; this file supplies the `svc.kernel.Service`
//! and the sealing callbacks backed by a machine-mode `kernel.Kernel`.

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

/// service is the machine kernel as a `svc.kernel.Service`: the launcher's
/// `create`, page-table, and scheduling operations all land here.
pub fn service(k: *Kernel) svc.kernel.Service {
    return root.service.service(k);
}

/// launch builds and runs the environment `image` describes in the environment
/// `config` provides, returning the status it left in a0.
pub fn launch(k: *Kernel, config: launcher.Config, image: launcher.Image) !u64 {
    var cfg = config;
    cfg.encrypt = sealCap;
    cfg.encrypt_ctx = k;
    cfg.decrypt = openCap;
    cfg.decrypt_ctx = k;
    cfg.run = runEnv;
    cfg.run_ctx = k;
    cfg.random = fill;
    cfg.random_ctx = k;
    cfg.attach_cap_server = attachCapServer;
    cfg.attach_cap_server_ctx = k;
    return launcher.launch(service(k), cfg, image);
}

/// sealCap seals `c` for `id` under the kernel's secret, which is the only
/// place the boot's capabilities are sealed.
fn sealCap(ctx: ?*anyopaque, c: cap.Cap, id: ID) anyerror!cap.Cap.Token {
    return kernelOf(ctx).mint(c, id);
}

/// openCap opens a capability the boot minted for itself (id 0).
fn openCap(ctx: ?*anyopaque, tok: cap.Cap.Token) anyerror!cap.Cap {
    const k = kernelOf(ctx);
    return cap.Cap.decrypt(&cap.deriveKey(k.secret, 0), tok);
}

/// runEnv runs the machine scheduler until the root environment stops.
fn runEnv(ctx: ?*anyopaque, id: ID) anyerror!void {
    _ = id;
    try kernelOf(ctx).run(0);
}

/// fill draws entropy from the machine's source.
fn fill(ctx: ?*anyopaque, buf: []u8) anyerror!void {
    try kernelOf(ctx).env.random(buf);
}

/// attachCapServer maps the environment's capability pipe at `addr`. The
/// boot's own identity has no kernel server, so `create` does not attach one
/// for the child; the launcher does it here, at the address the handoff names.
fn attachCapServer(ctx: ?*anyopaque, id: ID, addr: u64) anyerror!void {
    try kernelOf(ctx).attachKernelServer(id, addr);
}
