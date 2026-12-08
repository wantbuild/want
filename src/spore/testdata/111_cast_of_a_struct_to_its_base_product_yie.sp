.S = (#Struct {.a = B8 .b = B16})
.mk = \() S { {.a = 7 .b = 300} }
.f = \() (#Product B8 B16) {(#cast (#Product B8 B16) (mk))}
