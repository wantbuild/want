// Bug 3: a multi-statement body as a #match arm, written in parentheses.
.f = \(x: B32) B32 {
    (#match x {
        0 => 0,
        _ => (
            y = (#add x 1)
            y
        ),
    })
}
