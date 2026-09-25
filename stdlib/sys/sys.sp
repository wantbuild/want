ns = (#import "core:ns")

/// Ctx is the system context: the namespace `want run` hands to a tool
/// entrypoint. Unlike the hermetic build context (build.Ctx), a system context
/// carries the host resources a run may need — the job port, stdin/stdout/
/// stderr, the working directory, and network capability ports.
.Ctx = ns.NS

/// StdIO represents a std{in, out, err} port.
/// TODO: split in/out into InputStream and OutputStream
.StdIO = (#Port Unit Unit)

.FSPort = (#Port Unit Unit)

/// ctxPort recovers the raw port token a context entry binds. A context entry
/// is an AnyValue wrapping a Port token; unwrapAnyValue derefs the AnyValue
/// back to the (Port Unit Unit) it carries. `want run` binds stdin/stdout/
/// stderr/cwd/devnull by name; these are run-only resources, so they live in
/// the system context, not the hermetic build context.
.ctxPort = \(ctx: Ctx, name: String) StdIO {
    (#unwrapAnyValue (#Port Unit Unit) ((ns.get ctx name) 1))
}

/// NetBackend is what a container network interface is connected to.
/// `loopback` and `private` need no capability; `internet` requires a Port
/// granting internet access and `log` requires a Port granting a stream.
.NetBackend = (#TaggedUnion {
    .loopback = Unit
    .private  = Unit
    .internet = (#Port Unit Unit)
    .log      = (#Port Unit Unit)
})

/// net recovers a network backend from the context. `want run --net
/// <ifname>:<backend>` binds one at key `net/<ifname>`; scripts that expect
/// networking read it and pass it to linux.net. Networking is a run-only
/// capability, so it lives in the system context.
.net = \(ctx: Ctx, name: String) NetBackend {
    (#unwrapAnyValue NetBackend ((ns.get ctx name) 1))
}
