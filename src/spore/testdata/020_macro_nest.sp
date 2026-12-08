// Macro expansion nests: an inner macro call feeds an outer one.
.Ibx = (#fnr (x) x)
.Inc = (#fnr (x) (#add x 1))
.v = (Inc (Ibx (B32 41)))

(#check v 42)
