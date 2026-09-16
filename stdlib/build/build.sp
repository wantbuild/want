(#import "ns")

/// Ctx is the build context: a namespace of resources handed to every build
/// task. It maps the well-known names "stdin", "stdout", "stderr" and "sys"
/// to the ports a task uses to talk to the host.
(#def Ctx ns.NS)

/// Task is a well-defined unit of work handed to the host: the operator name
/// and the operator's input value. The field order mirrors sys.Task.
(#def Task (#Struct {
    op_name : String,
    input   : AnyValue,
}))

/// mkTask builds the task envelope a spawn sends through the sys port.
(#def mkTask \{op : String, input : AnyValue} Task {
    {op_name : op, input : input}
})

/// spawn asks the host to run the operator op on input, marshalling the task
/// through the sys port in the context. The task is UNCRAFTed to its base
/// Product before the port operation: the host unmarshals the plain
/// Product[String, AnyValue] shape.
(#def spawn \{ctx : Ctx, op : String, input : AnyValue} AnyValue {
    (#let {m: (ns.get ctx "sys")}
        (#match (#which m) {
            0: (#interact (#unwrapAnyValue (#Port Empty Empty) (#field m 0))
                    (#uncraft (mkTask op input))),
            1: (#interact (#unwrapAnyValue (#Port Empty Empty) (#field m 0))
                    (#uncraft (mkTask op input))),
        }))
})

/// ctxPort recovers the raw port token a well-known context entry binds. A
/// context entry is an AnyValue wrapping a Port token; unwrapAnyValue derefs
/// the AnyValue back to the (Port Empty Empty) it carries. The named key must
/// be present in the context (the build context always binds sys/stdin/stdout/
/// stderr).
(#def ctxPort \{ctx : Ctx, name : String} (#Port Empty Empty) {
    (#unwrapAnyValue (#Port Empty Empty) (#field (ns.get ctx name) 0))
})