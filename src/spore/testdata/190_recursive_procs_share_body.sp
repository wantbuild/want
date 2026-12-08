// f1 and f2 have identical bytes (a SELF apply) and the same input type, but
// different list outputs; they must not share an analyzer cache entry.
.f1 = \(x: (#List B8)) (#List B8) { (#apply self x) }
.f2 = \(x: (#List B8)) (#List B16) { (#apply self x) }
