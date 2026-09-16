// Standard preamble for spore compilations.
// Defines built-in symbols available in every spore program.

(#def Byte (#Array #Bit 8))
(#def B16 (#Array #Bit 16))
(#def B32 (#Array #Bit 32))
(#def B64 (#Array #Bit 64))
(#def B256 (#Array #Bit 256))

(#def String (#List Byte))
(#def Unit (#Product))
(#def Empty (#Sum))

(#def Maybe (#macro {elem} (#TaggedUnion {nothing: Unit, just: elem})))
(#def Result (#macro {elem} (#TaggedUnion {ok: elem, error: AnyValue})))
