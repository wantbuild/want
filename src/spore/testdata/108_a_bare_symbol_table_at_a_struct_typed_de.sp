.S = (#Struct {.x = B8 .y = B16})
.mk = \() S { {.y = 2 .x = 1} }
.f = \() B8 { s = (mk) s.x }
