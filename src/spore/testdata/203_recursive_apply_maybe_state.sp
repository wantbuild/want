// Bug 4c: a self-recursive #apply whose state tuple contains a Maybe.
// The Maybe alias must resolve to its Distinct (not an erased AnyValue), so
// the state tuple packs the value without an explicit #anyValue.
.M = (Maybe B32)
.step = \(n: B32, acc: M) M {
    (#match n {
        0 => acc,
        _ => (#apply self ((#Product B32 M) {n, acc})),
    })
}
