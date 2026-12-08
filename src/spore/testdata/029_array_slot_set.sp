// (xs 2 1) evaluates to a copy of xs with bit 2 set.
.g = \(xs: (#Array #Bit 8)) (#Array #Bit 8) {(xs 2 1)}

(#check (g 0) ((#Array #Bit 8) 4))
