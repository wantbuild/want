// #anyType boxes a type descriptor; #unwrap recovers it.
.f = \() AnyType { (#anyType B32) }
.g = \() Unit { _ = (#unwrap B32 (#anyType B32)) 0 }
