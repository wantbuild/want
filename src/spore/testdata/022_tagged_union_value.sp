// A single-case tagged-union literal decodes to payload 300, tag 1.
.f = \() (#TaggedUnion {.lo = B8 .hi = B16}) {((#TaggedUnion {.lo = B8 .hi = B16}) {.hi = 300})}

(#check (f) ((#TaggedUnion {.lo = B8 .hi = B16}) {.hi = 300}))
