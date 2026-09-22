// Standard preamble for spore compilations.
// Defines built-in symbols available in every spore program.
// Entries assigned with `.name = value` are exported: importers of a module
// see only its exported symbols, while plain assignments stay local.

.Byte = (#Array #Bit 8)
.B16  = (#Array #Bit 16)
.B32  = (#Array #Bit 32)
.B64  = (#Array #Bit 64)
.B256 = (#Array #Bit 256)

.String = (#List Byte)
.Unit   = (#Product)
.Empty  = (#Sum)

.Maybe  = (#macro (elem) (#TaggedUnion {
    .nothing = Unit
    .just    = elem
}))
.Result = (#macro (elem) (#TaggedUnion {
    .ok    = elem
    .error = AnyValue
}))
