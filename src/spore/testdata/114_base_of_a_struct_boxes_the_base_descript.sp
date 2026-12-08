.S = (#Struct {.a = B8 .b = B16})
.f = \() Bit { (#eq (#unwrap (#Product B8 B16) (#Base S)) (#unwrap (#Product B8 B16) (#anyType (#Product B8 B16)))) }

