.U = (#TaggedUnion {.n = B8 .u = Unit})
.f = \() AnyValue { t = (U {.n = 42}) (#anyValue t.n) }
.g = \() AnyValue { t = (U {.n = 42}) (#anyValue (t)) }

\Unit {
    (#check (#unwrap B8 (f)) 42)
    (#check (#unwrap B32 (g)) 0)
}
