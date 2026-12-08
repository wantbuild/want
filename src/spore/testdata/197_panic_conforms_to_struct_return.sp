// Bug 2: #panic (bottom type) must conform to a concrete non-Unit return.
.Release = (#Struct {.id = String})
.releaseError = \(av: AnyValue) Release { (#panic av) }
