zig  = (#import "want:lang/zig")
host = (#import "want:host")

/// main runs `zig build --watch` on the current working directory inside a
/// container running the Zig distribution pinned in the zig stdlib, with the
/// directory mounted read-write at /workspace and stdio wired to the host
/// terminal. The container's exit code is returned.

\(ctx: host.Ctx) AnyValue {
	(#anyValue (zig.watch ctx
		(host.ctxPort ctx "stdin")
		(host.ctxPort ctx "stdout")
		(host.ctxPort ctx "stderr")))
}
