// x is bound by assignment; g captures it, so calling g adds the bound x.
.f = \() B32 {
    x = (B32 5)
    g = \(y: B32) B32 { (#add x y) }
    (g 9)
}

(#check (f) 14)
