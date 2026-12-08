.S = (#Struct {.a = B8 .b = B16})
.P = (#Base S)
.f = \() P {(P {7, 300})}
.g = \() (#Base S) {((#Base S) {7, 300})}
