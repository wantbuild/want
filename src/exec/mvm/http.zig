//! http.zig is the mvm's HTTP port: the ask protocol a VM program uses to
//! make a privileged HTTP request through a host capability. The port is an
//! `HTTPClient`, which allows a set of URL prefixes; every request names the
//! session URL, which the host checks against those prefixes, so the program
//! can only reach the hosts it was granted.
//!
//! A `want:net/http` Session is a pure spore value (a client port plus a URL);
//! this file only implements the port's request protocol. The motor is a Sum
//! with one case per request body format: ReqString (a String body already in
//! the store) and ReqFS (an `wantfs.Segment` the host reads, so an artifact's
//! bytes never enter the VM). The sensor is the RespString case, a String
//! response.

const std = @import("std");
const sys = @import("sys");
const exec_root = @import("../root.zig");
const myc = @import("mycelium");
const mvm = @import("mvm");

/// ClientReq is the port's motor: the request the VM sends. The spore side
/// sees it as `(#TaggedUnion {.ReqString = ... .ReqFS = ...})`.
pub const ClientReq = union(enum) {
    ReqString: sys.http.StringReq,
    ReqFS: sys.http.FSReq,
    StringJSON: sys.http.StringJSONReq,
    FSJSON: sys.http.FSJSONReq,
};

/// ClientResp is the port's sensor: the response the host returns. The spore
/// side sees it as `(#TaggedUnion {.RespString = ... .JSONResult = ...})`.
pub const ClientResp = union(enum) {
    RespString: sys.http.RespString,
    JSONResult: sys.http.JsonResult,
};

const MarshaledClientReq = exec_root.task_marshaller.typeOfMarshal(ClientReq);
const MarshaledClientResp = exec_root.task_marshaller.typeOfMarshal(ClientResp);

/// HttpPort is the typed port a VM program holds: the capability to make
/// HTTP requests to a set of allowed URL prefixes. Its descriptor is the
/// marshaled ClientReq/ClientResp pair the spore `want:net/http` package names.
pub const HttpPort = myc.Port(MarshaledClientReq, MarshaledClientResp);

/// ClientCtx is the per-apply handler context: the job's Ctx plus the client
/// the port resolves to.
const ClientCtx = struct {
    jc: *sys.Ctx,
    client: *sys.http.HTTPClient,
};

/// askClient recovers the request motor, runs it through the client, and
/// marshals the response sensor into the job store so the VM can read it. A
/// refused URL or a transport failure returns an error (the job faults); only
/// the response bytes cross back into the VM.
fn askClient(ctx: *anyopaque, motor: MarshaledClientReq) anyerror!MarshaledClientResp {
    const self: *ClientCtx = @ptrCast(@alignCast(ctx));
    const jc = self.jc;
    const io = jc.io;
    var arena = std.heap.ArenaAllocator.init(jc.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const req = try exec_root.task_marshaller.unmarshal(ClientReq, alloc, io, jc.store.ro(), motor);
    switch (req) {
        .ReqString => |r| {
            var resp = try self.client.doStringString(jc, r);
            defer resp.deinit(jc.allocator);
            return try exec_root.task_marshaller.marshal(ClientResp, io, jc.store.wo(), .{ .RespString = resp });
        },
        .ReqFS => |r| {
            var resp = try self.client.doFSString(jc, r);
            defer resp.deinit(jc.allocator);
            return try exec_root.task_marshaller.marshal(ClientResp, io, jc.store.wo(), .{ .RespString = resp });
        },
        .StringJSON => |r| {
            const res = try self.client.doStringJSON(jc, r);
            return try exec_root.task_marshaller.marshal(ClientResp, io, jc.store.wo(), .{ .JSONResult = res });
        },
        .FSJSON => |r| {
            const res = try self.client.doFSJSON(jc, r);
            return try exec_root.task_marshaller.marshal(ClientResp, io, jc.store.wo(), .{ .JSONResult = res });
        },
    }
}

/// serve services the VM's pending request on an http client port: the typed
/// ask protocol with the marshaled ClientReq/ClientResp shapes.
pub fn serve(vm: *mvm.VM, jc: *sys.Ctx, client: *sys.http.HTTPClient) !void {
    var ctx = ClientCtx{ .jc = jc, .client = client };
    return vm.serveIOTyped(MarshaledClientReq, MarshaledClientResp, .{ .userdata = &ctx, .ask = askClient });
}
