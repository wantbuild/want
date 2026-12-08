// Bug 1: #unwrap T (#anyType T) recovers the boxed descriptor, so it can be
// used anywhere an AnyType is expected (e.g. a JSON request's out_type).
.f = \() AnyType { (#anyType (#List B32)) }
.g = \() AnyType { (#unwrap (#List B32) (#anyType (#List B32))) }

\Unit {
    (#check (#eq (f) (g)))
}
