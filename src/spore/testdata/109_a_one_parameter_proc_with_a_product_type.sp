.CSpec = (#Product B8 B16)
.f = \(c: CSpec) B8 {(c 0)}
.g = \(c: CSpec) AnyValue {(#anyValue (f c))}
.h = \() AnyValue {(#anyValue (f (CSpec {1, 2})))}
