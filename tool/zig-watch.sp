build = (#import "build")
zig   = (#import "zig")

/// main runs `zig build --watch` on the current working directory inside a
/// container running the Zig distribution pinned in the zig stdlib, with the
/// directory mounted read-write at /workspace and stdio wired to the host
/// terminal. The container's exit code is returned.

\(ctx: build.Ctx) AnyValue {
    (zig.watch ctx
        (build.ctxPort ctx "stdin")
        (build.ctxPort ctx "stdout")
        (build.ctxPort ctx "stderr"))
}
