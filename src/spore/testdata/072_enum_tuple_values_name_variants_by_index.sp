.F = (#Enum 2 {A, B, C})
.S = (#Struct {.f = F})
.g = \() S {{.f = F.C}}
