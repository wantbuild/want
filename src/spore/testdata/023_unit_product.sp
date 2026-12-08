// A B8 value crafted into a one-field Product[B8].
.f = \(x: B8) AnyValue {(#anyValue ((#Product B8) {x,}))}

(#check (f 7) (#anyValue ((#Product B8) {7,})))
