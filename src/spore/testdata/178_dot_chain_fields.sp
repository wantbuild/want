.Inner = (#Struct {.v = B32})
.Outer = (#Struct {.inner = Inner})
.f = \(x: Outer) B32 { x.inner.v }

(#check (f (Outer {.inner = (Inner {.v = 42})})) 42)
