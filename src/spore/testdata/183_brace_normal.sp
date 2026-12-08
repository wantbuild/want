ok = \() B32 {48879}
.f = \() (#Sum B32 AnyValue) {(#brace ok)}

\Unit {
    (#check (#which (f)) 0)
    (#check ((f) 0) 48879)
}
