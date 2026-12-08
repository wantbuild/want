// The def returns AnyValue, so each match arm erases to an AnyValue cell and
// differing concrete widths share the result type.
.f = \(x: B8) AnyValue {(#match x { 0 => (#anyValue 1), 1 => (#anyValue 256) })}

\Unit {
    (#check (f 0) (#anyValue 1))
    (#check (f 1) (#anyValue 256))
}
