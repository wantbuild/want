.f = \(h: B256) AnyValue {(#anyValue ((#Product B256) {h,}))}
.g = \() AnyValue {(#anyValue (f @1111111111111111111111111111111111111111111111111111111111111111))}
