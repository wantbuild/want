
// TODO move these into Spore standard library.
(def NSEntry (Product String AnyValue))
(def NS (List NSEntry)

/// Build context, a namespace of resources.
(def Ctx NS)

// ModuleConfig is the parsed contents of the WANT file.
(def ModuleConfig (#Struct {
})

// Module is the type of Modules in want.
(def Module (struct {
  // src is the FS for the module src.
  src : FS,
  // modcfg: is the module config, parsed from the WANT file.
  modcfg : ModuleConfig,
}))

// buildModule runs a build on the module
(defn buildModule {modcfg: ModuleConfig, fs : FS} Module
  ()
)
