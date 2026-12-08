// Array call assignment with a dynamic index.
.h = \(xs: (#Array #Bit 8), i: B32, v: B1) (#Array #Bit 8) {(xs i v)}

(#check (h 128 3 1) ((#Array #Bit 8) 136))
