// (p idx) reads the idx-th field of a Product.
.f = \(p: (#Product B8 B32)) B32 {(p 1)}

(#check (f {3, 42}) 42)
