bits = (#import "core:bits")

// b32AND zips the AND table over two B32s: 0b1100 & 0b1010 = 0b1000.
(#check (bits.b32AND (B32 12) (B32 10)) (B32 8))
