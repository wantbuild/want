ns = (#import "ns")

/// Ctx is the build context: a namespace of resources handed to every build
/// task. It maps the well-known names "stdin", "stdout", "stderr" and "sys"
/// to the ports a task uses to talk to the host.
.Ctx = ns.NS

/// Task is a well-defined unit of work handed to the host: the operator name
/// and the operator's input value. The field order mirrors sys.Task.
.Task = (#Struct {
    .op_name = String
    .input   = AnyValue
})

/// mkTask builds the task envelope a spawn sends through the sys port.
mkTask = \(op: String, input: AnyValue) Task {
    {.op_name = op .input = input}
}

/// spawn asks the host to run the operator op on input, marshalling the task
/// through the sys port in the context. The sys port's motor is the base
/// Product[String, AnyValue] of Task, so the task is UNCRAFTed to its base
/// Product before the port operation: the host unmarshals the plain
/// Product[String, AnyValue] shape.
.spawn = \(ctx: Ctx, op: String, input: AnyValue) AnyValue {
    m = (ns.get ctx "sys")
    (#match (#which m) {
        0: (#interact (#unwrapAnyValue (#Port (#Product String AnyValue) AnyValue) (#field m 1))
                (#uncraft (mkTask op input))),
        1: (#interact (#unwrapAnyValue (#Port (#Product String AnyValue) AnyValue) (#field m 1))
                (#uncraft (mkTask op input))),
    })
}

/// ctxPort recovers the raw port token a well-known context entry binds. A
/// context entry is an AnyValue wrapping a Port token; unwrapAnyValue derefs
/// the AnyValue back to the (Port Unit Unit) it carries. The named key must
/// be present in the context (the build context always binds sys/stdin/stdout/
/// stderr).
.ctxPort = \(ctx: Ctx, name: String) (#Port Unit Unit) {
    (#unwrapAnyValue (#Port Unit Unit) (#field (ns.get ctx name) 1))
}
