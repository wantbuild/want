// Bug 4b: a #match arm referencing a parameter of type (Maybe T).
.f = \(m: (Maybe B32), k: B32) Bit {
    (#match k {
        0 => (#eq (#which (#base m)) 0),
        1 => 0,
    })
}
