.mk = \(n: B32) (#Closure B32 B32 B32) { \(x: B32) B32 { (#add x n) } }
.f = \(u: Unit) B32 { ((mk 5) 7) }

