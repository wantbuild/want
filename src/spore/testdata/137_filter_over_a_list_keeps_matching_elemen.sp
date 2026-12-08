.isTwo = \(x: B32) Bit { (#eq x 2) }
.f = \(u: Unit) (#List B32) { (#filter ((#List B32) (#list [(B32 1), (B32 2), (B32 3), (B32 2)])) isTwo) }

