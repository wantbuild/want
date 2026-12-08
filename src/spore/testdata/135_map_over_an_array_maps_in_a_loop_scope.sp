.bump = \(x: B32) B32 { (#add x 1) }
.f = \(u: Unit) (#Array B32 3) { (#map ((#Array B32 3) [1, 2, 3]) bump) }

