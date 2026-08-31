(import "bits/ns")
(import "fs")

/// Ctx is the build context: a namespace of resources handed to every build
/// task. It maps the well-known names "stdin", "stdout", "stderr" and "sys"
/// to the ports a task uses to talk to the host.
(def Ctx ns.NS)

/// Dep is a delayed computation producing another Module.
(def Dep (Proc Ctx Module))

/// ModuleConfig holds the parsed contents of a WANT file.
(def ModuleConfig (List {
    ignore : (List String),
    deps   : (List (Product String Dep)),
}))

/// Module is the thing to build all at once: an FS plus its parsed config.
(def Module (List {
    src    : fs.FS,
    modcfg : ModuleConfig,
}))

/// DERIVED is a Proc that, given a context, produces a target FS. It is the
/// delayed computation derivers (e.g. ziglang.buildExec) consume.
(def DERIVED (Proc Ctx fs.FS))

/// InputStream is a port that reads bytes (stdin).
(def InputStream (Port Empty Byte))

/// OutputStream is a port that writes bytes (stdout/stderr).
(def OutputStream (Port Byte Empty))

/// stdin reads the build's stdin port out of ctx.
(def stdin \{ctx : Ctx} InputStream {
    (let {m: (ns.get ctx "stdin")}
        (match (which m) {
            0: (field m 0),
            1: (field m 0),
        }))
})

/// stdout reads the build's stdout port out of ctx.
(def stdout \{ctx : Ctx} OutputStream {
    (let {m: (ns.get ctx "stdout")}
        (match (which m) {
            0: (field m 0),
            1: (field m 0),
        }))
})

/// stderr reads the build's stderr port out of ctx.
(def stderr \{ctx : Ctx} OutputStream {
    (let {m: (ns.get ctx "stderr")}
        (match (which m) {
            0: (field m 0),
            1: (field m 0),
        }))
})

/// newCtx builds a build context from the four ports every task talks
/// through: stdin, stdout, stderr and the host sys port.
(def newCtx \{input : InputStream, output : OutputStream, errors : OutputStream, sys : AnyValue} Ctx {
    {stdin : input, stdout : output, stderr : errors, sys : sys}
})

/// Task is a unit of host work: an op name and its marshalled input.
(def Task (Product {
    name  : String,
    input : AnyValue,
}))

/// spawn asks the host to run the operator op on input, marshalling the task
/// through the sys port in the context.
(def spawn \{ctx : Ctx, op : String, input : AnyValue} AnyValue {
    (interact (ns.get ctx "sys") {op : op, input : input})
})