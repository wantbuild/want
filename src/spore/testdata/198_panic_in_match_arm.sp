// Bug 2: a #panic in a #match arm, with the match's expected type concrete.
.Release = (#Struct {.id = String})
.releaseError = \(av: AnyValue, bad: Bit) Release {
    (#match bad {
        1 => (#panic av),
        0 => {.id = "ok"},
    })
}
