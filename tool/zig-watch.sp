zig = (#import "want:zig")
sys = (#import "want:sys")

/// main runs `zig build --watch` on the current working directory inside a
/// container running the Zig distribution pinned in the zig stdlib, with the
/// directory mounted read-write at /workspace and stdio wired to the host
/// terminal. The container's exit code is returned.

\(ctx: sys.Ctx) AnyValue {
    (#anyValue (zig.watch ctx
        (sys.ctxPort ctx "stdin")
        (sys.ctxPort ctx "stdout")
        (sys.ctxPort ctx "stderr")))
}
