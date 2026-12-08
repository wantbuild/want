// Bug 3: a multi-statement body as a #match arm, written in parentheses.
.f = \(x: B32) B32 {
    (#match (#eq x 0) {
        0 => (
            y = (#add x 1)
            y
        ),
        1 => 0,
    })
}
