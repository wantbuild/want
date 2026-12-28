//! svc is the guest-side service layer: request/response protocols spoken over
//! `dev.Pipe` devices, plus the services built on them.
//!
//! `AskProtocol` is the generic protocol: a request goes out on lane 0 and a response
//! comes back on lane 1. Both lanes are single-producer single-consumer, so the
//! two ends synchronize through `dev.Pipe.Lane`'s `wait`/`wake` rather than a lock.

const std = @import("std");
const dev = @import("dnu/dev");

pub const cap = @import("cap.zig");
/// caps is an alias for the capability service, so callers can spell the
/// client `svc.caps.Client` and the type `svc.caps.Cap`.
pub const caps = cap;
pub const Cap = cap.Cap;
/// CapClient is the guest side of the capability service.
pub const CapClient = cap.Client;

/// random is the entropy service: an Ascon pool behind a two-lane pipe.
pub const random = @import("random.zig");
pub const Entropy256 = random.Entropy256;
pub const Random256 = random.Service256;
pub const Random256Client = random.Client256;
pub const Random256Server = random.Server256;

pub const health = @import("health.zig");
/// HealthNode is one end of the heartbeat service; `health.Side` says which.
pub const HealthNode = health.Node;

pub const time = @import("time.zig");
/// TimeClient and TimeServer are the two ends of the clock service.
pub const TimeClient = time.Client;
pub const TimeServer = time.Server;

pub const mem = @import("mem.zig");
pub const DynMemClient = mem.Client;
pub const DynMemServer = mem.Server;

pub const compute = @import("compute.zig");
/// ComputeClient and ComputeServer are the two ends of the compute service.
pub const ComputeClient = compute.Client;
pub const ComputeServer = compute.Server;

/// posix is the path/descriptor filesystem over the virtio-fs FUSE protocol
/// (`virtiofs.zig`). Guests use it to read and write the files on a `.fs`
/// mount.
pub const posix = @import("posix.zig");
/// http is the request/response HTTP device: a `Server` the host runs and a
/// `Client` a usermode guest drives over one shared region.
pub const http = @import("http.zig");
pub const HTTPServer = http.Server;
pub const HTTPClient = http.Client;

pub const cache = @import("cache.zig");
/// Cache keeps capabilities mounted in one space, least recently used first.
pub const MappedCache = cache.Cache;

pub const blobcache = @import("blobcache.zig");
/// BlobClient and BlobServer are the two ends of the content-addressed blob
/// service: a `Service` store behind a pipe.
pub const BlobClient = blobcache.Client;
pub const BlobServer = blobcache.Server;

/// bytestream is the one-way byte stream service: a `Sink` writes bytes into a
/// lane and a `Source` reads them out. The console is built on it.
pub const bytestream = @import("bytestream.zig");
pub const ByteSink = bytestream.Sink;
pub const ByteSource = bytestream.Source;

pub const socket = @import("socket.zig");

pub const kernel = @import("kernel.zig");

/// pagetable is the page-table service split out of the capability service.
pub const pagetable = @import("pagetable.zig");
/// devio is the device-I/O line service: IRQ binding and doorbell notify.
pub const devio = @import("devio.zig");
/// watch is the asynchronous wait service split out of the capability service.
pub const watch = @import("watch.zig");
/// blk is the guest block-device API.
pub const blk = @import("blk.zig");
/// virtio_blk is the virtio block device protocol and guest driver.
pub const virtio_blk = @import("virtio_blk.zig");

/// virtiofs is the FUSE protocol over a virtio split ring: a `Client` driver,
/// a `Server` device, and the `Service` a filesystem implements.
pub const virtiofs = @import("virtiofs.zig");
pub const VirtiofsClient = virtiofs.Client;
pub const VirtiofsServer = virtiofs.Server;
pub const VirtiofsService = virtiofs.Service;
/// SocketsClient and SocketsServer are the two ends of the socket service. The
/// plural names are deliberate: one pipe carries any number of sockets.
pub const SocketsClient = socket.Client;
pub const SocketsServer = socket.Server;

pub const AskProtocol = @import("ask.zig").AskProtocol;

/// ecall is the syscall protocol: one request lane per ecall arity and one
/// larger reply lane shared by all of them. `ECallService` is the trusted
/// side's ecall table, and `ECallClient`/`ECallServer` the two ends of the
/// transport.
pub const ecall = @import("ecall.zig");
pub const ECall = ecall.ECall;
pub const ECall0 = ecall.ECall0;
pub const ECall1 = ecall.ECall1;
pub const ECall2 = ecall.ECall2;
pub const ECall3 = ecall.ECall3;
pub const ECall4 = ecall.ECall4;
pub const ECall5 = ecall.ECall5;
pub const ECall6 = ecall.ECall6;
pub const ECallClient = ecall.Client;
pub const ECallServer = ecall.Server;
pub const ECallService = ecall.Service;
pub const RespBody = ecall.RespBody;

/// mach is the per-architecture thread state, so a service can hold a hart's
/// registers without depending on a particular machine.
pub const mach = @import("dnu/mach");
/// Thread is the hart state for this target.
pub const Thread = mach.Thread;

/// Fallible pairs a payload with a status code, so a fixed-size reply can
/// carry either a result or the reason there is none.
pub fn Fallible(comptime T: type, comptime E: type) type {
    return extern struct {
        payload: T,
        err: E, // OK means the payload is valid
    };
}

/// WireUnion tags an extern union so it can cross a device lane.
///
/// A wire message is a union of per-operation payloads plus a discriminator the
/// sender owns, and the protocol does not interpret either: the caller sets the
/// tag and reads the matching member. `U` must be an extern union, because the
/// result is an extern struct written straight to a lane, and every member must
/// be named by a field of `Tag`, so the payload and the discriminator cannot
/// drift apart.
///
/// `Tag` must be an enum with an explicit backing type (`enum(u32) { ... }`),
/// so both ends agree on the number of bytes the discriminator takes, and it
/// should be non-exhaustive (`{ ..., _ }`): the tag arrives from the other end
/// of the pipe, and a `_` lets a server switch on it with an `else` arm that
/// rejects what it does not know instead of trapping on an invalid enum value.
pub fn WireUnion(comptime U: type, comptime Tag: type) type {
    const info = @typeInfo(U);
    if (info != .@"union")
        @compileError("WireUnion requires an extern union, got " ++ @tagName(info));
    if (info.@"union".layout != .@"extern")
        @compileError("WireUnion requires an extern union, got a " ++ @tagName(info.@"union".layout) ++ " union");

    const tag_info = @typeInfo(Tag);
    if (tag_info != .@"enum")
        @compileError("WireUnion requires an enum tag, got " ++ @tagName(tag_info));
    // A tag is peer-supplied data, so it must be able to hold a value the enum
    // does not name: an exhaustive enum would make the server's `else` arm dead
    // code and turn an unknown tag into an invalid enum value.
    if (tag_info.@"enum".mode != .nonexhaustive)
        @compileError("WireUnion tag " ++ @typeName(Tag) ++
            " must be non-exhaustive: add a '_' field so unknown tags survive the wire");

    // Every payload has to be selectable, or a request could be sent that no
    // tag can name.
    for (info.@"union".field_names) |name| {
        if (!@hasField(Tag, name))
            @compileError("WireUnion tag " ++ @typeName(Tag) ++ " has no field named '" ++ name ++ "'");
    }

    return extern struct {
        data: U,
        tag: Tag,
    };
}
