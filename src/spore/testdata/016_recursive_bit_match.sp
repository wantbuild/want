// The arms mix Bit literals with a self-apply; every arm must analyze as the
// leaf Bit or the match's UNITE rejects mismatched arms.
.lte = \(a: B32, b: B32, i: B32) Bit {
    (#match (#eq i a) {
        1 => 1,
        0 => (#match (#eq i b) {
            1 => 0,
            0 => (#apply self ((#Product B32 B32 B32) {a, b, (#add i 1)})),
        }),
    })
}
.f = \(a: B32, b: B32) Bit {(lte a b 0)}

\Unit {
    (#check (f 3 5) 1)
    (#check (f 5 3) 0)
}
