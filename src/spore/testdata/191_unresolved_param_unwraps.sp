// `id`'s annotation Bogus does not resolve, so the parameter is an AnyValue
// cell; passing it to g (a B32 parameter) must unwrap it to B32.
.g = \(id: B32) B32 { id }
.f = \(id: Bogus) B32 { (g id) }
