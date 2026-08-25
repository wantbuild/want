(import "ns")

/// Build context, a namespace of resources.
(def Ctx ns.NS)

// Dep is a delayed computation producing another module.
(def Dep (Proc Ctx Module))

// ModuleConfig is the parsed contents of the WANT file.
(def ModuleConfig (#Struct {
    ignore: (List String),
    deps : (List (Product String Dep)),
})

// Module is the type of Modules in want.
(def Module (struct {
  // src is the FS for the module src.
  src : FS,
  // modcfg: is the module config, parsed from the WANT file.
  modcfg : ModuleConfig,
}))

(def InputStream (Port Empty Bytes))
(def OutputStream (Port Bytes Empty))

(def stdin \{ctx: Ctx} InputStream {
    (#unwrapAnyValue InputStream (ns.get ctx "stdin"))
})

(def stdout \{ctx: Ctx} OutputStream {
    (#unwrapAnyValue OutputStream (ns.get ctx "stdout"))
})

(def stderr \{ctx: Ctx} OutputStream {
    (#unwrapAnyValue OutputStream (ns.get ctx "stderr"))
})
