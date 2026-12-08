// A multi-parameter proc reads its input as a product: the body returns the
// first parameter.
.first = \(a: B32, b: B32) B32 {a}

(#check (first 286331153 572662306) 286331153)
