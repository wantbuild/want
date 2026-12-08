// A tagged-union literal's active case is selected by the body's export.
.Shape = (#TaggedUnion {.circle = B16 .square = B32})
.X = (Shape {.square = 9})
.f = \() B32 { X.square }

(#check (f) 9)
