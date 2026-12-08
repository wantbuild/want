// Bug 1: #anyType/#unwrap of a List type.
.f = \() AnyType { (#anyType (#List B32)) }
.g = \() Unit { _ = (#unwrap (#List B32) (#anyType (#List B32))) 0 }
