.S = (#Struct {.x = B8 .y = B16})
.f = \(s: S) B8 {s.x}
.g = \() B8 {(f {.y = 2 .x = 1})}
