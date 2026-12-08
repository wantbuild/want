// A #TaggedUnion's base is its Sum: the active case reads positionally and
// #which returns its index.
.U = (#TaggedUnion {.n = B8 .u = Unit})
.mk = \() U { {.n = 42} }
.f = \() B8 {((#base (mk)) 0)}
.g = \() B32 {(#which (#base (mk)))}

\Unit {
    (#check (f) 42)
    (#check (g) 0)
}
