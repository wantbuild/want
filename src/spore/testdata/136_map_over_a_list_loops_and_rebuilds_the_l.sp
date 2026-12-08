.bump = \(x: B32) B32 { (#add x 1) }
.f = \(u: Unit) (#List B32) { (#map ((#List B32) (#list [(B32 1), (B32 2), (B32 3)])) bump) }

