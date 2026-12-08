// (xs i) accesses the i-th element of an Array[Bit, 8].
.f = \(xs: (#Array #Bit 8), i: B32) Bit {(xs i)}

(#check (f 10 1) 1)
