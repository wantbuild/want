// id is a plain proc; f calls it.
.id = \(x: B32) B32 {x}
.f = \(y: B32) B32 {(id y)}

(#check (f 3735928559) 3735928559)
