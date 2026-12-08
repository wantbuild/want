// add1 doubles its input; the brace result's case 0 holds 42.
add1 = \(x: B32) B32 {(#add x x)}
.f = \() (#Sum B32 AnyValue) {(#brace add1 21)}

\Unit {
    (#check (#which (f)) 0)
    (#check ((f) 0) 42)
}
